import Foundation
import ImageIO
import PDFKit
import Compression
import CryptoKit
import SQLite3

// Integrity: is each file still whole? Uses the strongest check available for each file:
// 1. a checksum list (MHL or a plain list) that covers it,
// 2. the file's own structure: every video frame parsed, images decoded, archives' built-in checksums,
// 3. at least reading every byte (finds unreadable sectors and files that are only zeros).
// Nothing here writes to the files being checked.

enum IntegrityVerdict: Int, Comparable, Sendable, CaseIterable {
    case good = 0, readable = 1, suspect = 2, damaged = 3
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    var title: String {
        switch self {
        case .good: return "Good"
        case .readable: return "Read only"
        case .suspect: return "Suspect"
        case .damaged: return "Damaged"
        }
    }
}

struct IntegrityFinding: Sendable {
    var verdict: IntegrityVerdict
    var format: String            // "ProRes 422 HQ · MOV · 3840×2160"
    var method: String            // "Every frame parsed", "Matches checksum list", "Read every byte"
    var detail: String = ""       // one plain sentence when something is wrong
    var damageOffset: Int64?      // where the first problem is, when known
    var unreadable = false        // the drive itself failed to read part of the file

    static func good(_ format: String, _ method: String) -> Self { .init(verdict: .good, format: format, method: method) }
}

/// One copy of a damaged file found elsewhere, and what checking it showed.
struct CopyCheck: Identifiable, Sendable {
    let path: String
    var volume: String
    var size: Int64
    var finding: IntegrityFinding?    // nil while it is being checked
    var sameBytes: Bool?              // identical to the damaged file
    var differences = ""              // "differs in 1 place (48 MB)"
    var id: String { path }
    var isClean: Bool { finding.map { $0.verdict == .good || $0.verdict == .readable } ?? false && sameBytes != true }
}

struct IntegrityItem: Identifiable, Sendable {
    let id: Int
    var path: String
    let rel: String
    let size: Int64
    var finding: IntegrityFinding
    var copies: [CopyCheck] = []
    var lookingForCopies = false
    var restoredFrom: String?
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (rel as NSString).deletingLastPathComponent }
    var isProblem: Bool { finding.verdict >= .suspect }
}

// MARK: - Reading, with the time spent waiting on the drive measured

struct ReadFailure: Error { let offset: Int64 }

/// How long the check spends waiting on the drive, and the longest single wait.
final class IOMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var nanos: UInt64 = 0
    private var bytes: Int64 = 0
    private var stall: Double = 0
    private var stallFile = ""

    func add(_ n: UInt64, _ b: Int, file: String) {
        lock.lock()
        nanos += n
        bytes += Int64(b)
        let s = Double(n) / 1e9
        if s > stall { stall = s; stallFile = file }
        lock.unlock()
    }

    var totals: (nanos: UInt64, bytes: Int64) { lock.lock(); defer { lock.unlock() }; return (nanos, bytes) }

    /// The longest single read since the last call, and the file it was on.
    func takeStall() -> (seconds: Double, file: String) {
        lock.lock(); defer { lock.unlock() }
        let s = (stall, stallFile)
        stall = 0
        stallFile = ""
        return s
    }
}

final class TimedReader {
    let path: String
    let size: Int64
    let name: String
    private let fd: Int32
    private let meter: IOMeter?

    init?(_ path: String, meter: IOMeter?) {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        _ = fcntl(fd, F_NOCACHE, 1)
        var st = stat()
        guard fstat(fd, &st) == 0 else { Darwin.close(fd); return nil }
        self.fd = fd
        self.path = path
        self.size = Int64(st.st_size)
        self.name = (path as NSString).lastPathComponent
        self.meter = meter
    }

    deinit { Darwin.close(fd) }

    /// Reads up to `count` bytes at `offset`; fewer only at the end of the file.
    func read(into buf: UnsafeMutableRawPointer, at offset: Int64, count: Int) throws -> Int {
        var got = 0
        while got < count {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let n = pread(fd, buf + got, count - got, off_t(offset) + off_t(got))
            let t1 = DispatchTime.now().uptimeNanoseconds
            if n < 0 {
                if errno == EINTR { continue }
                meter?.add(t1 &- t0, 0, file: name)
                throw ReadFailure(offset: offset + Int64(got))
            }
            meter?.add(t1 &- t0, n, file: name)
            if n == 0 { break }
            got += n
        }
        return got
    }

    func bytes(at offset: Int64, count: Int) throws -> [UInt8] {
        guard count > 0, offset < size else { return [] }
        let want = Int(min(Int64(count), size - offset))
        var a = [UInt8](repeating: 0, count: want)
        let n = try a.withUnsafeMutableBytes { try read(into: $0.baseAddress!, at: offset, count: want) }
        if n < want { a.removeLast(want - n) }
        return a
    }

    /// The whole file in memory, read in large pieces (so the drive time is measured).
    func all(progress: (Int64) -> Void, keepGoing: () -> Bool) throws -> Data? {
        guard size <= Int64(Int.max / 2) else { return nil }
        var data = Data(count: Int(size))
        var off: Int64 = 0
        let piece = 8 << 20
        try data.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            guard let base = p.baseAddress else { return }
            while off < size {
                guard keepGoing() else { return }
                let want = Int(min(Int64(piece), size - off))
                let n = try read(into: base + Int(off), at: off, count: want)
                if n == 0 { break }
                off += Int64(n)
                progress(off)
            }
        }
        return off == size ? data : nil
    }

    /// Hands the file to `body` in large windows, in order. Stops early when `keepGoing` says so.
    func stream(from start: Int64 = 0, to end: Int64? = nil, window: Int = 8 << 20, keepGoing: () -> Bool,
                body: (UnsafeRawBufferPointer, Int64) throws -> Bool) throws {
        let stop = min(end ?? size, size)
        guard start < stop else { return }
        let buf = UnsafeMutableRawPointer.allocate(byteCount: window, alignment: 16384)
        defer { buf.deallocate() }
        var off = start
        while off < stop {
            guard keepGoing() else { return }
            let want = Int(min(Int64(window), stop - off))
            let n = try read(into: buf, at: off, count: want)
            if n == 0 { break }
            guard try body(UnsafeRawBufferPointer(start: buf, count: n), off) else { return }
            off += Int64(n)
        }
    }
}

// MARK: - Small helpers

extension Array where Element == UInt8 {
    func be16(_ i: Int) -> UInt16 { UInt16(self[i]) << 8 | UInt16(self[i + 1]) }
    func be32(_ i: Int) -> UInt32 {
        UInt32(self[i]) << 24 | UInt32(self[i + 1]) << 16 | UInt32(self[i + 2]) << 8 | UInt32(self[i + 3])
    }
    func be64(_ i: Int) -> UInt64 { UInt64(be32(i)) << 32 | UInt64(be32(i + 4)) }
    func le16(_ i: Int) -> UInt16 { UInt16(self[i]) | UInt16(self[i + 1]) << 8 }
    func le32(_ i: Int) -> UInt32 {
        UInt32(self[i]) | UInt32(self[i + 1]) << 8 | UInt32(self[i + 2]) << 16 | UInt32(self[i + 3]) << 24
    }
    func le64(_ i: Int) -> UInt64 { UInt64(le32(i)) | UInt64(le32(i + 4)) << 32 }
    func fourcc(_ i: Int) -> String {
        guard i + 4 <= count else { return "" }
        return String(decoding: self[i..<(i + 4)], as: UTF8.self)
    }
    /// Four bytes that could be a box or chunk name: printable ASCII.
    func isTag(_ i: Int) -> Bool {
        guard i + 4 <= count else { return false }
        for k in i..<(i + 4) where self[k] < 0x20 || self[k] > 0x7E { return false }
        return true
    }
    func has(_ bytes: [UInt8], at i: Int) -> Bool {
        guard i + bytes.count <= count else { return false }
        for (k, b) in bytes.enumerated() where self[i + k] != b { return false }
        return true
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    /// Continues a running CRC-32 (start from 0).
    static func update(_ crc: UInt32, _ p: UnsafeRawBufferPointer) -> UInt32 {
        var c = ~crc
        table.withUnsafeBufferPointer { t in
            for b in p { c = t[Int((c ^ UInt32(b)) & 0xFF)] ^ (c >> 8) }
        }
        return ~c
    }

    static func of(_ bytes: [UInt8]) -> UInt32 { bytes.withUnsafeBytes { update(0, $0) } }
}

/// The longest run of zero bytes: where it starts and how long it is.
func longestZeroRun(_ p: UnsafeRawBufferPointer) -> (start: Int, length: Int) {
    guard let base = p.baseAddress else { return (0, 0) }
    let n = p.count
    var best = (start: 0, length: 0)
    var run = -1
    var i = 0
    while i < n {
        if i + 8 <= n && base.loadUnaligned(fromByteOffset: i, as: UInt64.self) == 0 {
            if run < 0 { run = i }
            i += 8
            continue
        }
        if p[i] == 0 {
            if run < 0 { run = i }
        } else if run >= 0 {
            if i - run > best.length { best = (run, i - run) }
            run = -1
        }
        i += 1
    }
    if run >= 0 && n - run > best.length { best = (run, n - run) }
    return best
}

func isAllZero(_ p: UnsafeRawBufferPointer) -> Bool {
    let z = longestZeroRun(p)
    return z.length == p.count
}

/// "1.4 GB in", or "near the start" for the first megabyte.
func whereIn(_ offset: Int64) -> String {
    offset < 1_000_000 ? "near the start" : "\(Fmt.bytes(offset)) in"
}

/// 1:28 or 1:02:45.
func clockTime(_ seconds: Double) -> String {
    let t = max(0, Int(seconds.rounded(.down)))
    return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
                     : String(format: "%d:%02d", t / 60, t % 60)
}

// MARK: - Raw DEFLATE (zip entries, gzip members)

/// Streams raw DEFLATE data through the system decoder.
final class Inflater {
    private let stream: UnsafeMutablePointer<compression_stream>
    private let out: UnsafeMutablePointer<UInt8>
    private let outSize = 1 << 20
    private(set) var finished = false
    private var ready = false

    init?() {
        stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        out = UnsafeMutablePointer<UInt8>.allocate(capacity: outSize)
        // On failure the memory is released by deinit.
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { return nil }
        ready = true
    }

    deinit {
        if ready { compression_stream_destroy(stream) }
        stream.deallocate()
        out.deallocate()
    }

    /// Feeds compressed bytes. Returns how many were used, or nil when the data is not valid DEFLATE.
    /// Once the stream ends, `finished` is true and the rest of the input is left unused.
    func feed(_ input: UnsafeRawBufferPointer, last: Bool, output: (UnsafeRawBufferPointer) -> Void) -> Int? {
        guard !finished else { return 0 }
        let src: UnsafePointer<UInt8>
        if let b = input.baseAddress { src = b.assumingMemoryBound(to: UInt8.self) } else { src = UnsafePointer(out) }
        stream.pointee.src_ptr = src
        stream.pointee.src_size = input.count
        let flags: Int32 = last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0
        while true {
            stream.pointee.dst_ptr = out
            stream.pointee.dst_size = outSize
            let status = compression_stream_process(stream, flags)
            let produced = outSize - stream.pointee.dst_size
            if produced > 0 { output(UnsafeRawBufferPointer(start: out, count: produced)) }
            if status == COMPRESSION_STATUS_ERROR { return nil }
            if status == COMPRESSION_STATUS_END { finished = true; break }
            // More output may be pending only when the output buffer filled up.
            if stream.pointee.dst_size > 0 && stream.pointee.src_size == 0 { break }
            if stream.pointee.dst_size > 0 && produced == 0 { break }
        }
        return input.count - stream.pointee.src_size
    }
}

// MARK: - Checksum lists (MHL 1.x, ASC MHL, plain lists)

struct ManifestEntry: Sendable {
    let kind: String          // xxh64, md5, sha1, sha256, or the name of a type this app can't compute
    let hex: String
    let size: Int64?
    let source: String        // "Silverstack list, 3 Nov 2026"
    var supported: Bool { ["xxh64", "md5", "sha1", "sha256"].contains(kind) }
}

enum Manifests {
    static let listExtensions: Set<String> = ["mhl", "xxh64", "md5", "sha1", "sha256", "xxhash"]

    static func isList(_ path: String) -> Bool {
        listExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Reads every list it is given into one table, keyed by the absolute path of the file it covers.
    /// Newer lists win when two cover the same file.
    static func load(_ paths: [String]) -> [String: ManifestEntry] {
        let dated = paths.map { p -> (String, Date) in
            let attrs = try? FileManager.default.attributesOfItem(atPath: p)
            return (p, attrs?[.modificationDate] as? Date ?? .distantPast)
        }.sorted { $0.1 < $1.1 }
        var table: [String: ManifestEntry] = [:]
        for (path, date) in dated {
            guard let data = FileManager.default.contents(atPath: path) else { continue }
            let day = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .none)
            if (path as NSString).pathExtension.lowercased() == "mhl" {
                let p = MHLParser(data: data)
                let folder = (path as NSString).deletingLastPathComponent
                // ASC MHL lists live in an "ascmhl" folder and name files relative to the folder above it.
                let base = (folder as NSString).lastPathComponent.lowercased() == "ascmhl"
                    ? (folder as NSString).deletingLastPathComponent : folder
                let who = p.tool.isEmpty ? "checksum list" : "\(p.tool) list"
                for e in p.entries {
                    let abs = ((base as NSString).appendingPathComponent(e.path) as NSString).standardizingPath
                    table[abs] = ManifestEntry(kind: e.kind, hex: e.hex, size: e.size, source: "\(who), \(day)")
                }
            } else {
                let ext = (path as NSString).pathExtension.lowercased()
                let base = (path as NSString).deletingLastPathComponent
                let text = String(decoding: data, as: UTF8.self)
                for line in text.split(whereSeparator: \.isNewline) {
                    let s = line.trimmingCharacters(in: .whitespaces)
                    guard let space = s.firstIndex(of: " ") else { continue }
                    let hex = String(s[..<space]).lowercased()
                    var rel = s[space...].trimmingCharacters(in: .whitespaces)
                    if rel.hasPrefix("*") { rel.removeFirst() }
                    guard !rel.isEmpty, hex.allSatisfy(\.isHexDigit) else { continue }
                    let kind: String
                    switch hex.count {
                    case 16: kind = "xxh64"
                    case 32: kind = "md5"
                    case 40: kind = "sha1"
                    case 64: kind = "sha256"
                    default: kind = ext
                    }
                    let abs = ((base as NSString).appendingPathComponent(rel) as NSString).standardizingPath
                    table[abs] = ManifestEntry(kind: kind, hex: hex, size: nil,
                                               source: "\((path as NSString).lastPathComponent), \(day)")
                }
            }
        }
        return table
    }

    /// The checksum of a whole file in the list's format.
    static func hash(_ r: TimedReader, kind: String, keepGoing: () -> Bool, progress: (Int64) -> Void) throws -> String? {
        var xx = XXH64()
        var md5 = Insecure.MD5()
        var sha1 = Insecure.SHA1()
        var sha256 = SHA256()
        var done: Int64 = 0
        var finished = true
        try r.stream(keepGoing: { let k = keepGoing(); if !k { finished = false }; return k }) { p, _ in
            switch kind {
            case "xxh64": xx.update(p)
            case "md5": md5.update(bufferPointer: p)
            case "sha1": sha1.update(bufferPointer: p)
            default: sha256.update(bufferPointer: p)
            }
            done += Int64(p.count)
            progress(done)
            return true
        }
        guard finished else { return nil }
        switch kind {
        case "xxh64": return xx.hex()
        case "md5": return md5.finalize().map { String(format: "%02x", $0) }.joined()
        case "sha1": return sha1.finalize().map { String(format: "%02x", $0) }.joined()
        default: return sha256.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}

/// Reads MHL 1.x (<file>, <size>, <xxhash64be>…) and ASC MHL (<path size=…>, <xxh64>…).
final class MHLParser: NSObject, XMLParserDelegate {
    struct Entry { var path = ""; var size: Int64?; var kind = ""; var hex = "" }
    private(set) var entries: [Entry] = []
    private(set) var tool = ""
    private var current: Entry?
    private var text = ""
    private var inCreator = false
    private static let kinds: [String: String] = [
        "xxhash64be": "xxh64", "xxh64": "xxh64", "xxhash64": "xxh64dec", "md5": "md5", "sha1": "sha1",
        "sha256": "sha256", "xxh128": "xxh128", "xxh3": "xxh3", "c4": "c4", "xxhash": "xxhash32",
    ]

    init(data: Data) {
        super.init()
        let p = XMLParser(data: data)
        p.delegate = self
        p.parse()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        text = ""
        switch name.lowercased() {
        case "hash": current = Entry()
        case "creatorinfo": inCreator = true
        case "path": if let s = attributes["size"], let n = Int64(s) { current?.size = n }
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = name.lowercased()
        switch key {
        case "hash":
            if let e = current, !e.path.isEmpty, !e.kind.isEmpty { entries.append(e) }
            current = nil
        case "creatorinfo": inCreator = false
        case "file", "path": current?.path = value
        case "size": current?.size = Int64(value)
        case "tool", "name":
            if inCreator && tool.isEmpty && key == "tool" { tool = value.components(separatedBy: " ").first ?? value }
        default:
            if current != nil, current?.kind.isEmpty == true, let kind = Self.kinds[key], !value.isEmpty {
                if kind == "xxh64dec" {
                    // MHL 1.x writes plain xxhash64 as a decimal number.
                    if value.allSatisfy(\.isNumber), let n = UInt64(value) {
                        current?.kind = "xxh64"
                        current?.hex = String(format: "%016llx", n)
                    } else {
                        current?.kind = "xxh64"
                        current?.hex = value.lowercased()
                    }
                } else {
                    current?.kind = kind
                    current?.hex = value.lowercased()
                }
            }
        }
        text = ""
    }
}

// MARK: - The checker

/// What one file check can tell the screen while it runs.
final class CheckProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var _done: Int64 = 0
    private var _activity = ""
    private var _format = ""
    func set(done: Int64? = nil, activity: String? = nil, format: String? = nil) {
        lock.lock()
        if let done { _done = done }
        if let activity { _activity = activity }
        if let format { _format = format }
        lock.unlock()
    }
    var state: (done: Int64, activity: String, format: String) {
        lock.lock(); defer { lock.unlock() }
        return (_done, _activity, _format)
    }
}

struct CheckOptions: Sendable {
    var decode = false             // also decode every video frame (slow)
}

enum IntegrityChecker {
    static let mediaExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mxf", "braw", "r3d", "ari", "crm", "mts", "m2ts", "avi", "mkv", "wav", "aif", "aiff",
        "mp3", "m4a", "jpg", "jpeg", "png", "tif", "tiff", "dng", "cr2", "cr3", "nef", "arw", "raf", "heic",
    ]
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "tif", "tiff", "heic", "heif", "avif", "dng", "cr2", "cr3", "crw", "nef", "nrw", "arw",
        "srf", "sr2", "raf", "orf", "rw2", "pef", "srw", "x3f", "erf", "3fr", "iiq", "gif", "bmp", "psd", "webp",
        "exr", "jp2", "tga", "ico",
    ]

    /// Checks one file. Never writes to it.
    static func check(path: String, manifest: ManifestEntry?, options: CheckOptions, meter: IOMeter?,
                      progress: CheckProgress, keepGoing: @escaping () -> Bool) -> IntegrityFinding {
        guard let r = TimedReader(path, meter: meter) else {
            return IntegrityFinding(verdict: .damaged, format: extLabel(path), method: "Couldn't open",
                                    detail: "Stowmap couldn't open it: \(String(cString: strerror(errno))).")
        }
        let ext = (path as NSString).pathExtension.lowercased()
        if r.size == 0 {
            let media = mediaExtensions.contains(ext)
            return IntegrityFinding(verdict: media ? .damaged : .readable, format: label(ext), method: "Empty",
                                    detail: media ? "The file is empty: 0 bytes." : "")
        }
        do {
            // 1. A checksum list is the strongest evidence there is.
            if let m = manifest, m.supported {
                progress.set(activity: "Checking against the list")
                if let size = m.size, size != r.size {
                    var f = try structure(r, ext: ext, options: options, progress: progress, keepGoing: keepGoing)
                    f.verdict = .damaged
                    f.method = "Checksum list"
                    f.detail = "Size differs from the checksum list (\(Fmt.bytes(r.size)) now, \(Fmt.bytes(size)) when listed). "
                        + f.detail
                    return f
                }
                guard let hex = try Manifests.hash(r, kind: m.kind, keepGoing: keepGoing,
                                                    progress: { progress.set(done: $0 / 2) }) else {
                    return IntegrityFinding(verdict: .readable, format: label(ext), method: "Stopped")
                }
                if hex == m.hex {
                    let shape = (try? quickFormat(r, ext: ext)) ?? label(ext)
                    return .good(shape, "Matches the \(m.source)")
                }
                var f = try structure(r, ext: ext, options: options, progress: progress, keepGoing: keepGoing)
                f.verdict = .damaged
                f.method = "Checksum list"
                let located = f.detail.isEmpty ? "" : " " + f.detail
                f.detail = "Its contents changed since the \(m.source): the checksum no longer matches.\(located)"
                return f
            }
            var f = try structure(r, ext: ext, options: options, progress: progress, keepGoing: keepGoing)
            if let m = manifest, !m.supported, f.verdict <= .readable {
                f.method += " (the list uses \(m.kind), which Stowmap can't compute)"
            }
            return f
        } catch let e as ReadFailure {
            return IntegrityFinding(verdict: .damaged, format: label(ext), method: "Read failed",
                                    detail: "The drive couldn't read part of it (\(whereIn(e.offset))). The disk or connection may be failing.",
                                    damageOffset: e.offset, unreadable: true)
        } catch {
            return IntegrityFinding(verdict: .damaged, format: label(ext), method: "Read failed",
                                    detail: "Stowmap couldn't read it: \(error.localizedDescription)")
        }
    }

    /// The format-aware check, chosen by what the file actually starts with.
    static func structure(_ r: TimedReader, ext: String, options: CheckOptions, progress: CheckProgress,
                          keepGoing: @escaping () -> Bool) throws -> IntegrityFinding {
        let head = try r.bytes(at: 0, count: 64)
        let bmffTags: Set<String> = ["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot", "uuid"]
        if head.count >= 8 && bmffTags.contains(head.fourcc(4)) {
            return try MediaCheck.bmff(r, ext: ext, options: options, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: [0x06, 0x0E, 0x2B, 0x34]) || ext == "mxf" {
            return try MediaCheck.mxf(r, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) || head.starts(with: [0xFF, 0xD8, 0xFF])
            || head.starts(with: [0x49, 0x49, 0x2A, 0x00]) || head.starts(with: [0x4D, 0x4D, 0x00, 0x2A])
            || imageExtensions.contains(ext) {
            return try image(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        let tag = head.fourcc(0)
        if ["RIFF", "RIFX", "RF64", "BW64", "FORM"].contains(tag) {
            return try riff(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: [0x50, 0x4B, 0x03, 0x04]) || head.starts(with: [0x50, 0x4B, 0x05, 0x06]) {
            return try zip(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: [0x1F, 0x8B]) {
            return try gzip(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: Array("%PDF".utf8)) || ext == "pdf" {
            return try pdf(r, progress: progress, keepGoing: keepGoing)
        }
        if head.starts(with: Array("SQLite format 3".utf8)) {
            return try sqlite(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing)
    }

    /// A short format label without a full check (used when a checksum already proved the file).
    static func quickFormat(_ r: TimedReader, ext: String) throws -> String {
        let head = try r.bytes(at: 0, count: 64)
        if head.count >= 8, ["ftyp", "moov", "mdat", "wide", "free"].contains(head.fourcc(4)) {
            return MediaCheck.quickLabel(r, ext: ext)
        }
        return label(ext)
    }

    static func extLabel(_ path: String) -> String { label((path as NSString).pathExtension.lowercased()) }

    static func label(_ ext: String) -> String {
        switch ext {
        case "": return "File"
        case "prproj": return "Premiere Pro project"
        case "aep": return "After Effects project"
        case "drp": return "DaVinci Resolve project"
        case "lrcat": return "Lightroom catalog"
        default: return ext.uppercased()
        }
    }

    // MARK: every byte

    static func generic(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        progress.set(activity: "Reading every byte", format: label(ext))
        var anyData = false
        var tailZeros: Int64 = 0
        try r.stream(keepGoing: keepGoing) { p, off in
            let z = longestZeroRun(p)
            if z.length == p.count {
                tailZeros += Int64(p.count)
            } else {
                anyData = true
                // Zeros at the very end of this piece start the tail.
                tailZeros = z.start + z.length == p.count ? Int64(z.length) : 0
            }
            progress.set(done: off + Int64(p.count))
            return true
        }
        if !anyData {
            return IntegrityFinding(verdict: .damaged, format: label(ext), method: "Read every byte",
                                    detail: "The whole file is zeros: its contents never made it to the disk.",
                                    damageOffset: 0)
        }
        // A long run of zeros at the end of a camera file is where a copy stopped.
        let camera: Set<String> = ["r3d", "ari", "braw", "crm", "mts", "m2ts", "mkv", "avi", "mp3"]
        if camera.contains(ext) && tailZeros >= 1_000_000 && tailZeros * 10 >= r.size {
            return IntegrityFinding(verdict: .suspect, format: label(ext), method: "Read every byte",
                                    detail: "The last \(Fmt.bytes(tailZeros)) are zeros, which usually means a copy stopped before it finished.",
                                    damageOffset: r.size - tailZeros)
        }
        return IntegrityFinding(verdict: .readable, format: label(ext), method: "Read every byte")
    }

    // MARK: images

    static func image(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        progress.set(activity: "Reading", format: label(ext))
        guard r.size <= 2_000_000_000, let data = try r.all(progress: { progress.set(done: $0) }, keepGoing: keepGoing) else {
            return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        let bytes = [UInt8](data)
        if bytes.allSatisfy({ $0 == 0 }) {
            return IntegrityFinding(verdict: .damaged, format: label(ext), method: "Read every byte",
                                    detail: "The whole file is zeros: its contents never made it to the disk.", damageOffset: 0)
        }
        var problems: [String] = []
        var offset: Int64?
        var shape = label(ext)
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            shape = "PNG"
            if let (why, at) = pngChunks(bytes) { problems.append(why); offset = at }
        } else if bytes.starts(with: [0xFF, 0xD8]) {
            shape = "JPEG"
            if let (why, at) = jpegMarkers(bytes) { problems.append(why); offset = at }
        }
        progress.set(activity: "Decoding the picture")
        let decoded = decodeImage(data)
        if let size = decoded.size { shape += " · \(size)" }
        if let why = decoded.problem { problems.append(why) }
        if problems.isEmpty {
            return .good(shape, decoded.size == nil ? "Structure checked" : "Decoded in full")
        }
        return IntegrityFinding(verdict: .damaged, format: shape, method: "Decoded in full",
                                detail: problems.joined(separator: " "), damageOffset: offset)
    }

    /// Every PNG chunk carries its own CRC-32; recompute them all.
    static func pngChunks(_ b: [UInt8]) -> (String, Int64)? {
        var i = 8
        var sawEnd = false
        while i + 12 <= b.count {
            let len = Int(b.be32(i))
            guard b.isTag(i + 4), len >= 0, i + 12 + len <= b.count else {
                return ("The picture data breaks off \(whereIn(Int64(i))): the file is cut short or overwritten.", Int64(i))
            }
            let want = b.be32(i + 8 + len)
            let got = b.withUnsafeBytes { p in CRC32.update(0, UnsafeRawBufferPointer(rebasing: p[(i + 4)..<(i + 8 + len)])) }
            if want != got {
                return ("Part of the picture changed (\(b.fourcc(i + 4)) checksum fails \(whereIn(Int64(i)))).", Int64(i))
            }
            if b.fourcc(i + 4) == "IEND" { sawEnd = true; break }
            i += 12 + len
        }
        return sawEnd ? nil : ("Cut off: the end of the picture is missing.", Int64(i))
    }

    /// Walks JPEG markers and makes sure the picture reaches its end marker.
    static func jpegMarkers(_ b: [UInt8]) -> (String, Int64)? {
        var i = 2
        while i + 2 <= b.count {
            guard b[i] == 0xFF else { return ("The picture's structure breaks \(whereIn(Int64(i))).", Int64(i)) }
            let m = b[i + 1]
            if m == 0xFF { i += 1; continue }                  // fill byte
            if m == 0xD9 { return nil }                         // end of image
            if m == 0x01 || (0xD0...0xD7).contains(m) { i += 2; continue }
            guard i + 4 <= b.count else { break }
            let len = Int(b.be16(i + 2))
            guard len >= 2, i + 2 + len <= b.count else { return ("Cut off: the end of the picture is missing.", Int64(i)) }
            i += 2 + len
            if m == 0xDA {
                // Entropy-coded data runs to the next marker that isn't a stuffed zero or a restart.
                var k = i
                while k + 1 < b.count {
                    if b[k] == 0xFF && b[k + 1] != 0x00 && !(0xD0...0xD7).contains(b[k + 1]) { break }
                    k += 1
                }
                if k + 1 >= b.count { return ("Cut off: the end of the picture is missing.", Int64(b.count)) }
                let z = b.withUnsafeBytes { p in longestZeroRun(UnsafeRawBufferPointer(rebasing: p[i..<k])) }
                if z.length >= 65_536 {
                    return ("A \(Fmt.bytes(Int64(z.length))) block of the picture is zeros (\(whereIn(Int64(i + z.start)))).", Int64(i + z.start))
                }
                i = k
            }
        }
        return ("Cut off: the end of the picture is missing.", Int64(b.count))
    }

    /// Decodes the full picture with macOS's own image decoders.
    static func decodeImage(_ data: Data) -> (size: String?, problem: String?) {
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, opts) else {
            return (nil, "macOS doesn't recognise it as a picture.")
        }
        guard CGImageSourceGetCount(src) > 0 else { return (nil, "macOS can't find a picture in it.") }
        var size: String?
        if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int {
            size = "\(w)×\(h)"
        }
        let decode = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let image = CGImageSourceCreateImageAtIndex(src, 0, decode) else {
            return (size, "macOS can't decode the picture.")
        }
        _ = image.width
        let status = CGImageSourceGetStatusAtIndex(src, 0)
        if status != .statusComplete {
            return (size, status == .statusIncomplete ? "Cut off: the picture is incomplete." : "macOS reports the picture as damaged.")
        }
        return (size, nil)
    }

    // MARK: RIFF / IFF (WAV, AIFF, AVI, After Effects)

    static func riff(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        let h = try r.bytes(at: 0, count: 12)
        guard h.count == 12 else { return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing) }
        let tag = h.fourcc(0)
        let big = tag == "RIFX" || tag == "FORM"
        let form = h.fourcc(8)
        var shape: String
        switch form {
        case "WAVE": shape = "WAV"
        case "AIFF", "AIFC": shape = "AIFF"
        case "AVI ": shape = "AVI"
        case "Egg!": shape = "After Effects project"
        default: shape = label(ext)
        }
        progress.set(activity: "Checking structure", format: shape)
        var declared = Int64(big ? h.be32(4) : h.le32(4)) + 8
        var byteRate: Int64 = 0
        // Walks the chunks. Standard RIFF/IFF pads odd-sized chunks to an even length; not every
        // writer does (After Effects among them), so the walk is tried both ways.
        func walk(pad: Bool) throws -> (problem: String?, at: Int64?) {
            var dataSize64: Int64?
            var off: Int64 = 12
            while off + 8 <= r.size {
                let c = try r.bytes(at: off, count: 8)
                guard c.count == 8, c.isTag(0) else {
                    if c.allSatisfy({ $0 == 0 }) && off >= min(declared, r.size) - 8 { break }       // padding after the end
                    return ("The file's structure breaks \(whereIn(off)).", off)
                }
                let id = c.fourcc(0)
                var size = Int64(big ? c.be32(4) : c.le32(4))
                if id == "ds64" {
                    let d = try r.bytes(at: off + 8, count: 16)
                    if d.count == 16 { declared = Int64(d.le64(0)) + 8; dataSize64 = Int64(d.le64(8)) }
                }
                if id == "data" && size == 0xFFFF_FFFF, let d = dataSize64 { size = d }
                if id == "fmt " {
                    let f = try r.bytes(at: off + 8, count: 16)
                    if f.count == 16 {
                        let rate = Int(f.le32(4)), bits = Int(f.le16(14))
                        byteRate = Int64(f.le32(8))
                        shape = "WAV · \(rate / 1000 > 0 ? "\(rate / 1000) kHz" : "\(rate) Hz") · \(bits)-bit"
                        progress.set(format: shape)
                    }
                }
                if off + 8 + size > r.size {
                    if (id == "data" || id == "SSND") && byteRate > 0 {
                        let missing = Double(off + 8 + size - r.size) / Double(byteRate)
                        return ("Cut off: the last \(missing >= 60 ? clockTime(missing) : String(format: "%.1f s", missing)) of audio is missing.", off)
                    }
                    return ("Cut off: the file is shorter than its own structure says (\(Fmt.bytes(off + 8 + size - r.size)) missing).", off)
                }
                off += 8 + size + (pad ? (size & 1) : 0)
            }
            return (nil, nil)
        }
        var (problem, at) = try walk(pad: true)
        if problem != nil {
            let second = try walk(pad: false)
            if second.problem == nil { problem = nil; at = nil }
        }
        // When the file is exactly as long as its own header says, it isn't cut off: a chunk layout
        // Stowmap doesn't follow is its limitation, not damage.
        let headerMatches = abs(declared - r.size) <= 1
        var method = "Structure checked, every byte read"
        if problem != nil && headerMatches && !(shape.hasPrefix("WAV") || shape == "AIFF") {
            problem = nil
            at = nil
            method = "Length matches its header, every byte read"
        }
        if problem == nil && declared > r.size + 1 {
            problem = "Cut off: the file is \(Fmt.bytes(declared - r.size)) shorter than its header says."
            at = r.size
        }
        progress.set(activity: "Reading every byte")
        try r.stream(keepGoing: keepGoing) { _, o in progress.set(done: o); return true }
        if let problem {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Structure checked", detail: problem, damageOffset: at)
        }
        return .good(shape, method)
    }

    /// Runs one of macOS's own tools on the file; true when it reports no problem.
    /// Used before calling an archive damaged, so a reading quirk in Stowmap never condemns a good file.
    static func secondOpinion(_ tool: String, _ args: [String], stdin: String?) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: tool) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if let stdin {
            guard let h = FileHandle(forReadingAtPath: stdin) else { return false }
            p.standardInput = h
        }
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationReason == .exit && p.terminationStatus == 0
    }

    // MARK: ZIP (and formats built on it: Resolve .drp, Office, Keynote)

    static func zip(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        let shape = ext == "drp" ? "DaVinci Resolve project" : (ext == "zip" ? "ZIP archive" : "\(label(ext)) (ZIP)")
        progress.set(activity: "Finding the archive's directory", format: shape)
        let tailLen = Int(min(r.size, 65_557 + 20))
        let tail = try r.bytes(at: r.size - Int64(tailLen), count: tailLen)
        var eocd = -1
        var k = tail.count - 22
        while k >= 0 {
            if tail[k] == 0x50 && tail[k + 1] == 0x4B && tail[k + 2] == 0x05 && tail[k + 3] == 0x06 { eocd = k; break }
            k -= 1
        }
        guard eocd >= 0 else {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Archive checked",
                                    detail: "Cut off: the archive's directory at the end of the file is missing.", damageOffset: r.size)
        }
        var count = Int64(tail.le16(eocd + 10))
        var cdSize = Int64(tail.le32(eocd + 12))
        var cdOffset = Int64(tail.le32(eocd + 16))
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF, eocd >= 20,
           tail.has([0x50, 0x4B, 0x06, 0x07], at: eocd - 20) {
            let rec = Int64(tail.le64(eocd - 20 + 8))
            let z = try r.bytes(at: rec, count: 56)
            if z.count == 56 && z.starts(with: [0x50, 0x4B, 0x06, 0x06]) {
                count = Int64(z.le64(32))
                cdSize = Int64(z.le64(40))
                cdOffset = Int64(z.le64(48))
            }
        }
        guard cdOffset + cdSize <= r.size, cdSize < 1 << 31 else {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Archive checked",
                                    detail: "The archive's directory points past the end of the file.", damageOffset: cdOffset)
        }
        let cd = try r.bytes(at: cdOffset, count: Int(cdSize))
        struct Entry { var name: String; var method: Int; var crc: UInt32; var comp: Int64; var full: Int64; var local: Int64; var encrypted: Bool }
        var entries: [Entry] = []
        var i = 0
        while i + 46 <= cd.count && entries.count < Int(count) {
            guard cd.has([0x50, 0x4B, 0x01, 0x02], at: i) else {
                return IntegrityFinding(verdict: .damaged, format: shape, method: "Archive checked",
                                        detail: "The archive's directory is damaged.", damageOffset: cdOffset + Int64(i))
            }
            let flags = Int(cd.le16(i + 8))
            let nameLen = Int(cd.le16(i + 28)), extraLen = Int(cd.le16(i + 30)), commentLen = Int(cd.le16(i + 32))
            guard i + 46 + nameLen + extraLen + commentLen <= cd.count else { break }
            var e = Entry(name: String(decoding: cd[(i + 46)..<(i + 46 + nameLen)], as: UTF8.self),
                          method: Int(cd.le16(i + 10)), crc: cd.le32(i + 16), comp: Int64(cd.le32(i + 20)),
                          full: Int64(cd.le32(i + 24)), local: Int64(cd.le32(i + 42)), encrypted: flags & 1 != 0)
            // ZIP64 sizes live in an extra field when the 32-bit ones are full.
            var x = i + 46 + nameLen
            let xEnd = x + extraLen
            while x + 4 <= xEnd {
                let id = cd.le16(x), len = Int(cd.le16(x + 2))
                if id == 0x0001 {
                    var p = x + 4
                    if e.full == 0xFFFF_FFFF, p + 8 <= x + 4 + len { e.full = Int64(cd.le64(p)); p += 8 }
                    if e.comp == 0xFFFF_FFFF, p + 8 <= x + 4 + len { e.comp = Int64(cd.le64(p)); p += 8 }
                    if e.local == 0xFFFF_FFFF, p + 8 <= x + 4 + len { e.local = Int64(cd.le64(p)) }
                }
                x += 4 + len
            }
            entries.append(e)
            i += 46 + nameLen + extraLen + commentLen
        }
        var bad: [String] = []
        var firstBad: Int64?
        var skipped = 0
        var checked = 0
        var done: Int64 = 0
        for e in entries where !e.name.hasSuffix("/") {
            guard keepGoing() else { break }
            progress.set(activity: "Checking \(e.name)")
            let lh = try r.bytes(at: e.local, count: 30)
            guard lh.count == 30, lh.starts(with: [0x50, 0x4B, 0x03, 0x04]) else {
                bad.append(e.name); firstBad = firstBad ?? e.local; continue
            }
            let start = e.local + 30 + Int64(lh.le16(26)) + Int64(lh.le16(28))
            guard start + e.comp <= r.size else { bad.append(e.name); firstBad = firstBad ?? start; continue }
            if e.encrypted || (e.method != 0 && e.method != 8) {
                skipped += 1
                try r.stream(from: start, to: start + e.comp, keepGoing: keepGoing) { _, _ in true }
                continue
            }
            var crc: UInt32 = 0
            var produced: Int64 = 0
            var ok = true
            if e.method == 0 {
                try r.stream(from: start, to: start + e.comp, keepGoing: keepGoing) { p, o in
                    crc = CRC32.update(crc, p)
                    produced += Int64(p.count)
                    progress.set(done: o + Int64(p.count))
                    return true
                }
            } else {
                guard let inf = Inflater() else { skipped += 1; continue }
                var fed: Int64 = 0
                try r.stream(from: start, to: start + e.comp, keepGoing: keepGoing) { p, o in
                    fed += Int64(p.count)
                    let used = inf.feed(p, last: fed >= e.comp) { out in
                        crc = CRC32.update(crc, out)
                        produced += Int64(out.count)
                    }
                    if used == nil { ok = false; return false }
                    progress.set(done: o + Int64(p.count))
                    return !inf.finished
                }
                if !inf.finished { ok = false }
            }
            checked += 1
            done += e.comp
            if !ok || crc != e.crc || produced != e.full {
                let why = !ok ? "won't unpack" : (produced != e.full ? "unpacks to \(Fmt.bytes(produced)), not \(Fmt.bytes(e.full))" : "checksum differs")
                bad.append("\((e.name as NSString).lastPathComponent): \(why)")
                firstBad = firstBad ?? start
            }
        }
        if !bad.isEmpty, secondOpinion("/usr/bin/unzip", ["-tqq", r.path], stdin: nil) {
            // macOS's own unzip reads every entry without complaint, so Stowmap's reading is the odd one out.
            return .good(shape, "Every entry's checksum (confirmed by unzip)")
        }
        if !bad.isEmpty {
            let list = bad.prefix(3).joined(separator: "; ")
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Every entry's checksum",
                                    detail: "\(bad.count) of \(entries.count) item\(entries.count == 1 ? "" : "s") inside are damaged (\(list)\(bad.count > 3 ? "…" : "")).",
                                    damageOffset: firstBad)
        }
        if skipped > 0 && checked == 0 {
            return IntegrityFinding(verdict: .readable, format: shape, method: "Structure checked (contents encrypted or packed in a way Stowmap can't unpack)")
        }
        return .good(shape, "Every entry's checksum")
    }

    // MARK: gzip (Premiere .prproj, .gz)

    static func gzip(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        let shape = ext == "prproj" ? "Premiere Pro project" : "Gzip file"
        progress.set(activity: "Unpacking", format: shape)
        var off: Int64 = 0
        var members = 0
        while off < r.size {
            let h = try r.bytes(at: off, count: 10)
            if members > 0 && h.allSatisfy({ $0 == 0 }) { break }       // padding after the last member
            guard h.count == 10, h[0] == 0x1F, h[1] == 0x8B, h[2] == 8 else {
                return IntegrityFinding(verdict: .damaged, format: shape, method: "Unpacked in full",
                                        detail: "The data breaks off \(whereIn(off)).", damageOffset: off)
            }
            let flags = h[3]
            var p = off + 10
            if flags & 4 != 0 { let x = try r.bytes(at: p, count: 2); guard x.count == 2 else { break }; p += 2 + Int64(x.le16(0)) }
            for bit in [UInt8(8), 16] where flags & bit != 0 {
                // A zero-terminated name or comment.
                var found = false
                while !found && p < r.size {
                    let s = try r.bytes(at: p, count: 256)
                    if let z = s.firstIndex(of: 0) { p += Int64(z) + 1; found = true } else { p += Int64(s.count) }
                }
            }
            if flags & 2 != 0 { p += 2 }
            guard let inf = Inflater() else { return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing) }
            var crc: UInt32 = 0
            var length: UInt64 = 0
            var consumed: Int64 = 0
            var broken = false
            // The system decoder doesn't stop by itself when more bytes follow the packed data, so it is
            // given exactly the packed part: everything up to the 8-byte trailer at the end of the file.
            let packedEnd = r.size - 8
            guard packedEnd > p else {
                return IntegrityFinding(verdict: .damaged, format: shape, method: "Unpacked in full",
                                        detail: "Cut off: the end of the file is missing.", damageOffset: r.size)
            }
            try r.stream(from: p, to: packedEnd, keepGoing: keepGoing) { buf, o in
                guard let used = inf.feed(buf, last: o + Int64(buf.count) >= packedEnd, output: { out in
                    crc = CRC32.update(crc, out)
                    length += UInt64(out.count)
                }) else { broken = true; return false }
                consumed += Int64(used)
                progress.set(done: o + Int64(used))
                return !inf.finished
            }
            guard !broken, inf.finished else {
                if secondOpinion("/usr/bin/gzip", ["-t"], stdin: r.path) {
                    return .good(shape, "Unpacked in full (confirmed by gzip)")
                }
                let at = p + consumed
                return IntegrityFinding(verdict: .damaged, format: shape, method: "Unpacked in full",
                                        detail: broken ? "The packed data is damaged \(whereIn(at))." : "Cut off: the end of the file is missing.",
                                        damageOffset: at)
            }
            let t = try r.bytes(at: p + consumed, count: 8)
            guard t.count == 8, t.le32(0) == crc, t.le32(4) == UInt32(truncatingIfNeeded: length) else {
                if secondOpinion("/usr/bin/gzip", ["-t"], stdin: r.path) {
                    return .good(shape, "Unpacked in full (confirmed by gzip)")
                }
                return IntegrityFinding(verdict: .damaged, format: shape, method: "Unpacked in full",
                                        detail: t.count < 8 ? "Cut off: the end of the file is missing." : "Its contents changed: the built-in checksum doesn't match.",
                                        damageOffset: p + consumed)
            }
            members += 1
            off = p + consumed + 8
            break                                  // one member: the trailer is the end of the file
        }
        return .good(shape, "Unpacked in full, checksum matches")
    }

    // MARK: PDF

    static func pdf(_ r: TimedReader, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        progress.set(activity: "Reading", format: "PDF")
        guard r.size < 2_000_000_000, let data = try r.all(progress: { progress.set(done: $0) }, keepGoing: keepGoing) else {
            return try generic(r, ext: "pdf", progress: progress, keepGoing: keepGoing)
        }
        let end = [UInt8](data.suffix(2048))
        let eof = Array("%%EOF".utf8)
        var hasEnd = false
        if end.count >= eof.count {
            for k in 0...(end.count - eof.count) where end.has(eof, at: k) { hasEnd = true; break }
        }
        progress.set(activity: "Opening the document")
        let doc = PDFDocument(data: data)
        let pages = doc?.pageCount ?? 0
        if doc == nil || pages == 0 {
            return IntegrityFinding(verdict: .damaged, format: "PDF", method: "Opened",
                                    detail: hasEnd ? "macOS can't open it." : "Cut off: the end of the document is missing.")
        }
        if !hasEnd {
            return IntegrityFinding(verdict: .suspect, format: "PDF · \(pages) page\(pages == 1 ? "" : "s")", method: "Opened",
                                    detail: "It opens, but the end of the file is missing, so the last part may be lost.")
        }
        return .good("PDF · \(pages) page\(pages == 1 ? "" : "s")", "Opened, every page found")
    }

    // MARK: SQLite (Lightroom catalogs, Final Cut events, app databases)

    static func sqlite(_ r: TimedReader, ext: String, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        let shape = ext == "lrcat" ? "Lightroom catalog" : (ext == "fcpevent" ? "Final Cut event" : "Database (\(label(ext)))")
        progress.set(activity: "Checking the database", format: shape)
        let h = try r.bytes(at: 0, count: 100)
        guard h.count == 100 else { return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing) }
        var page = Int64(h.be16(16))
        if page == 1 { page = 65_536 }
        if page >= 512, r.size % page != 0 {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Database check",
                                    detail: "Cut off: the database isn't a whole number of pages long.", damageOffset: r.size)
        }
        var db: OpaquePointer?
        let uri = URL(fileURLWithPath: r.path).absoluteString + "?immutable=1&mode=ro"
        defer { if db != nil { sqlite3_close(db) } }
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            return try generic(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA integrity_check(20)", -1, &stmt, nil) == SQLITE_OK else {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Database check",
                                    detail: "The database won't open: \(String(cString: sqlite3_errmsg(db))).")
        }
        defer { sqlite3_finalize(stmt) }
        var messages: [String] = []
        while keepGoing() {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) { messages.append(String(cString: c)) }
            else if rc == SQLITE_DONE { break }
            else { messages.append(String(cString: sqlite3_errmsg(db))); break }
        }
        progress.set(done: r.size)
        if messages == ["ok"] { return .good(shape, "Database integrity check") }
        return IntegrityFinding(verdict: .damaged, format: shape, method: "Database integrity check",
                                detail: "The database is damaged: \(messages.first ?? "unknown problem").")
    }
}

// MARK: - Salvage

enum Salvage {
    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// Saves the part of a damaged picture that still decodes, as "Name (salvaged).jpg" beside it.
    /// The original is never changed. Rows where decoding gave up (flat grey at the bottom) are cut off.
    /// Returns the new file's path and how much of the picture's height survived.
    static func picture(_ path: String) throws -> (path: String, kept: Double) {
        guard let data = FileManager.default.contents(atPath: path) else { throw Failure(text: "It couldn't be read.") }
        let opts = [kCGImageSourceShouldCache: false] as CFDictionary
        let decode = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        var picture: CGImage?
        if let src = CGImageSourceCreateWithData(data as CFData, opts), CGImageSourceGetCount(src) > 0 {
            picture = CGImageSourceCreateImageAtIndex(src, 0, decode)
        }
        if picture == nil {
            // A cut-off picture decodes the way a half-loaded web image does: hand it over as unfinished data.
            let inc = CGImageSourceCreateIncremental(opts)
            CGImageSourceUpdateData(inc, data as CFData, false)
            picture = CGImageSourceCreateImageAtIndex(inc, 0, decode)
        }
        guard let image = picture else { throw Failure(text: "Nothing in it can be decoded, so there is nothing to salvage.") }
        let w = image.width, h = image.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                                 space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let raw = ctx.data else { throw Failure(text: "The picture is too large to salvage here.") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = raw.bindMemory(to: UInt8.self, capacity: w * h * 4)
        // The context's memory holds the top row first. Walk up from the bottom while rows are what a decoder
        // leaves where data ran out: flat mid-grey, or nothing at all (transparent).
        func flatGrey(_ row: Int) -> Bool {
            let base = row * w * 4
            let r0 = Int(px[base]), g0 = Int(px[base + 1]), b0 = Int(px[base + 2]), a0 = Int(px[base + 3])
            let empty = a0 == 0
            guard empty || (abs(r0 - g0) <= 3 && abs(g0 - b0) <= 3 && (110...146).contains(g0)) else { return false }
            var x = 0
            while x < w {
                let i = base + x * 4
                if empty {
                    if px[i + 3] != 0 { return false }
                } else if abs(Int(px[i]) - r0) > 3 || abs(Int(px[i + 1]) - g0) > 3 || abs(Int(px[i + 2]) - b0) > 3 {
                    return false
                }
                x += max(1, w / 256)
            }
            return true
        }
        var keep = h
        while keep > 1 && flatGrey(keep - 1) { keep -= 1 }
        guard let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: w, height: keep)) else {
            throw Failure(text: "The readable part couldn't be cut out.")
        }
        let folder = (path as NSString).deletingLastPathComponent
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        var out = (folder as NSString).appendingPathComponent("\(stem) (salvaged).jpg")
        var n = 2
        while FileManager.default.fileExists(atPath: out) {
            out = (folder as NSString).appendingPathComponent("\(stem) (salvaged \(n)).jpg")
            n += 1
        }
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw Failure(text: "Couldn't write next to the original.")
        }
        CGImageDestinationAddImage(dest, cropped, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure(text: "Couldn't write next to the original.") }
        return (out, Double(keep) / Double(h))
    }
}
