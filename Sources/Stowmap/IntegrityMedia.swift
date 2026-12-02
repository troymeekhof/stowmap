import Foundation
import AVFoundation

// Media-aware checks with no checksum to compare against.
// QuickTime / MP4: reads the file's index (every track's frame list), then reads every frame and checks
// that it is where the index says, inside the file, and shaped the way its codec requires:
//   ProRes: the frame's own size field and 'icpf' tag, and its picture size.
//   H.264 / HEVC: the chain of NAL unit lengths adds up exactly, header bits are legal, and no byte
//   pattern appears that the codec forbids (00 00 00, 00 00 01, 00 00 02 inside a unit).
//   Blocks of zeros inside compressed frames, the classic sign of a damaged copy.
// MXF: walks every KLV packet from start to end and looks for the footer.
// Optional: decodes every frame with macOS's own decoders, as playback would.

enum MediaCheck {
    private static let proRes: [String: String] = [
        "apch": "ProRes 422 HQ", "apcn": "ProRes 422", "apcs": "ProRes 422 LT", "apco": "ProRes 422 Proxy",
        "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ",
    ]
    private static let names: [String: String] = [
        "aprn": "ProRes RAW", "aprh": "ProRes RAW HQ", "avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC", "hev1": "HEVC",
        "dvh1": "HEVC (Dolby Vision)", "dvhe": "HEVC (Dolby Vision)", "AVdn": "DNxHD", "AVdh": "DNxHR", "mjpa": "Motion JPEG",
        "jpeg": "Motion JPEG", "mp4v": "MPEG-4", "av01": "AV1", "vp09": "VP9", "xd5b": "XDCAM HD422", "xdvc": "XDCAM",
        "raw ": "Uncompressed", "2vuy": "Uncompressed 8-bit", "v210": "Uncompressed 10-bit",
    ]
    private static let imageBrands: Set<String> = ["heic", "heix", "heim", "heis", "mif1", "msf1", "avif", "avis", "crx "]

    // MARK: index

    private final class Track {
        var id: UInt32 = 0
        var handler = ""
        var codec = ""
        var width = 0
        var height = 0
        var nalLength = 0          // AVC/HEVC length-prefix size; 0 = not NAL based
        var hevc = false
        var timescale: UInt32 = 0
        var duration: UInt64 = 0
        var timedSamples = 0       // from stts
        var sizes: [UInt32] = []
        var fixedSize: UInt32 = 0
        var sampleCount = 0
        var stsc: [(first: Int, per: Int)] = []
        var chunks: [Int64] = []
        var external = false
        var tableProblem = false
        var trexSize: UInt32 = 0
        var fragmentSamples = 0

        var isVideo: Bool { handler == "vide" }
        var name: String { MediaCheck.proRes[codec] ?? MediaCheck.names[codec] ?? codec.trimmingCharacters(in: .whitespaces) }

        /// Seconds into the clip at a given frame number (approximate).
        func time(ofSample s: Int) -> Double? {
            let n = max(sampleCount, fragmentSamples)
            guard timescale > 0, duration > 0, n > 0 else { return nil }
            return Double(s) * Double(duration) / Double(timescale) / Double(n)
        }
    }

    private struct Span {
        var offset: Int64
        var size: Int64
        var track: Int
        var sample: Int
        var frame: Bool
    }

    /// Child boxes inside [start, end) of a buffer: (type, payload start, end). Nil when malformed.
    private static func children(_ a: [UInt8], _ start: Int, _ end: Int) -> [(type: String, start: Int, end: Int)]? {
        var out: [(String, Int, Int)] = []
        var i = start
        while i + 8 <= end {
            var size = Int(a.be32(i))
            var header = 8
            if size == 1 {
                guard i + 16 <= end else { return nil }
                size = Int(clamping: a.be64(i + 8))
                header = 16
            } else if size == 0 {
                size = end - i
            }
            if size == 0 && a.be32(i) == 0 { break }               // QuickTime's 32-bit terminator
            guard size >= header, i + size <= end, a.isTag(i + 4) else { return nil }
            out.append((a.fourcc(i + 4), i + header, i + size))
            i += size
        }
        return out
    }

    private static func parseTrack(_ a: [UInt8], _ s: Int, _ e: Int) -> Track {
        let t = Track()
        func walk(_ s: Int, _ e: Int) {
            guard let kids = children(a, s, e) else { t.tableProblem = true; return }
            for k in kids {
                let p = k.start, n = k.end - k.start
                switch k.type {
                case "mdia", "minf", "stbl", "dinf", "edts":
                    walk(p, k.end)
                case "tkhd":
                    if n >= 24 { t.id = a[p] == 1 ? a.be32(p + 20) : a.be32(p + 12) }
                case "mdhd":
                    if a[p] == 1, n >= 32 { t.timescale = a.be32(p + 20); t.duration = a.be64(p + 24) }
                    else if n >= 20 { t.timescale = a.be32(p + 12); t.duration = UInt64(a.be32(p + 16)) }
                case "hdlr":
                    if n >= 12 { t.handler = a.fourcc(p + 8) }
                case "dref":
                    if n >= 8, let refs = children(a, p + 8, k.end) {
                        for r in refs where r.end - r.start >= 4 && a[r.start + 3] & 1 == 0 { t.external = true }
                    }
                case "stsd":
                    guard n >= 16 else { t.tableProblem = true; break }
                    let entry = p + 8
                    let entrySize = Int(a.be32(entry))
                    guard entrySize >= 16, entry + entrySize <= k.end else { t.tableProblem = true; break }
                    t.codec = a.fourcc(entry + 4)
                    if entrySize >= 36 { t.width = Int(a.be16(entry + 32)); t.height = Int(a.be16(entry + 34)) }
                    if entrySize > 86, let ext = children(a, entry + 86, entry + entrySize) {
                        for x in ext {
                            if x.type == "avcC", x.end - x.start >= 5 { t.nalLength = Int(a[x.start + 4] & 3) + 1 }
                            if x.type == "hvcC", x.end - x.start >= 22 { t.nalLength = Int(a[x.start + 21] & 3) + 1; t.hevc = true }
                        }
                    }
                case "stts":
                    guard n >= 8 else { t.tableProblem = true; break }
                    let count = Int(a.be32(p + 4))
                    guard p + 8 + count * 8 <= k.end else { t.tableProblem = true; break }
                    var total = 0
                    for i in 0..<count { total += Int(a.be32(p + 8 + i * 8)) }
                    t.timedSamples = total
                case "stsz":
                    guard n >= 12 else { t.tableProblem = true; break }
                    t.fixedSize = a.be32(p + 4)
                    t.sampleCount = Int(a.be32(p + 8))
                    if t.fixedSize == 0 {
                        guard p + 12 + t.sampleCount * 4 <= k.end else { t.tableProblem = true; break }
                        t.sizes = (0..<t.sampleCount).map { a.be32(p + 12 + $0 * 4) }
                    }
                case "stz2":
                    guard n >= 12 else { t.tableProblem = true; break }
                    let field = Int(a[p + 7])
                    t.sampleCount = Int(a.be32(p + 8))
                    let q = p + 12
                    switch field {
                    case 16 where q + t.sampleCount * 2 <= k.end: t.sizes = (0..<t.sampleCount).map { UInt32(a.be16(q + $0 * 2)) }
                    case 8 where q + t.sampleCount <= k.end: t.sizes = (0..<t.sampleCount).map { UInt32(a[q + $0]) }
                    case 4 where q + (t.sampleCount + 1) / 2 <= k.end:
                        t.sizes = (0..<t.sampleCount).map { i in UInt32(i % 2 == 0 ? a[q + i / 2] >> 4 : a[q + i / 2] & 0xF) }
                    default: t.tableProblem = true
                    }
                case "stsc":
                    guard n >= 8 else { t.tableProblem = true; break }
                    let count = Int(a.be32(p + 4))
                    guard p + 8 + count * 12 <= k.end else { t.tableProblem = true; break }
                    t.stsc = (0..<count).map { (Int(a.be32(p + 8 + $0 * 12)), Int(a.be32(p + 12 + $0 * 12))) }
                case "stco":
                    guard n >= 8 else { t.tableProblem = true; break }
                    let count = Int(a.be32(p + 4))
                    guard p + 8 + count * 4 <= k.end else { t.tableProblem = true; break }
                    t.chunks = (0..<count).map { Int64(a.be32(p + 8 + $0 * 4)) }
                case "co64":
                    guard n >= 8 else { t.tableProblem = true; break }
                    let count = Int(a.be32(p + 4))
                    guard p + 8 + count * 8 <= k.end else { t.tableProblem = true; break }
                    t.chunks = (0..<count).map { Int64(bitPattern: a.be64(p + 8 + $0 * 8)) }
                default:
                    break
                }
            }
        }
        walk(s, e)
        return t
    }

    /// Where every frame (or, for fixed-size audio, every chunk) of a track should be.
    private static func spans(for t: Track, index: Int, into out: inout [Span]) {
        guard !t.external, !t.chunks.isEmpty, !t.stsc.isEmpty else { return }
        var entry = 0
        var sample = 0
        for (ci, chunkOffset) in t.chunks.enumerated() {
            let chunk = ci + 1
            while entry + 1 < t.stsc.count && t.stsc[entry + 1].first <= chunk { entry += 1 }
            let per = t.stsc[entry].per
            guard per > 0 else { continue }
            if t.fixedSize > 0 {
                out.append(Span(offset: chunkOffset, size: Int64(per) * Int64(t.fixedSize), track: index, sample: sample, frame: false))
                sample += per
            } else {
                var off = chunkOffset
                for _ in 0..<per {
                    guard sample < t.sizes.count else { t.tableProblem = true; return }
                    let size = Int64(t.sizes[sample])
                    out.append(Span(offset: off, size: size, track: index, sample: sample, frame: t.isVideo))
                    off += size
                    sample += 1
                }
            }
        }
        if sample != t.sampleCount { t.tableProblem = true }
    }

    /// A label from the index only, for files already proven by a checksum.
    static func quickLabel(_ r: TimedReader, ext: String) -> String {
        guard let index = try? readIndex(r) else { return ext.uppercased() }
        return label(index.tracks, ext: ext, brand: index.brand)
    }

    private static func label(_ tracks: [Track], ext: String, brand: String) -> String {
        let container = ext.isEmpty ? (brand == "qt  " ? "MOV" : "MP4") : ext.uppercased()
        guard let v = tracks.first(where: { $0.isVideo }) else {
            if let a = tracks.first(where: { $0.handler == "soun" }) { return "\(container) · audio (\(a.name))" }
            return container
        }
        return "\(v.name) · \(container)" + (v.width > 0 ? " · \(v.width)×\(v.height)" : "")
    }

    private struct Index {
        var boxes: [(type: String, offset: Int64, size: Int64)] = []
        var brand = ""
        var compatible: [String] = []
        var tracks: [Track] = []
        var moovFound = false
        var structureBreak: Int64?
        var cutBox: (type: String, offset: Int64, missing: Int64)?
        var strayTail = false
        var moovProblem = false
        var fragmented = false
        var zeroTail: Int64?           // the rest of the file is zeros from here (pre-allocated, never filled)
    }

    private static func readIndex(_ r: TimedReader) throws -> Index {
        var ix = Index()
        var off: Int64 = 0
        while off < r.size {
            if r.size - off < 8 {
                let t = try r.bytes(at: off, count: Int(r.size - off))
                ix.strayTail = t.contains { $0 != 0 }
                break
            }
            let h = try r.bytes(at: off, count: 16)
            var size = Int64(h.be32(0))
            var header: Int64 = 8
            if size == 1 {
                guard h.count >= 16 else { ix.structureBreak = off; break }
                size = Int64(bitPattern: h.be64(8))
                header = 16
            } else if size == 0 {
                size = r.size - off
            }
            guard h.isTag(4), size >= header else {
                // Zeros where the next box should start: often a pre-allocated file a camera never finished.
                if h.prefix(8).allSatisfy({ $0 == 0 }) && !ix.boxes.isEmpty {
                    var rest = true
                    try r.stream(from: off, keepGoing: { true }) { p, _ in
                        if !isAllZero(p) { rest = false; return false }
                        return true
                    }
                    if rest { ix.zeroTail = off; break }
                }
                ix.structureBreak = off
                break
            }
            let type = h.fourcc(4)
            if off + size > r.size {
                ix.cutBox = (type, off, off + size - r.size)
                ix.boxes.append((type, off, r.size - off))
                if type == "moov" { ix.moovFound = true; ix.moovProblem = true }
                break
            }
            ix.boxes.append((type, off, size))
            if type == "ftyp" {
                let f = try r.bytes(at: off + header, count: Int(min(size - header, 256)))
                if f.count >= 4 { ix.brand = f.fourcc(0) }
                var k = 8
                while k + 4 <= f.count { ix.compatible.append(f.fourcc(k)); k += 4 }
            }
            if type == "moof" { ix.fragmented = true }
            if type == "moov" && !ix.moovFound {
                ix.moovFound = true
                guard size - header < 1 << 30 else { ix.moovProblem = true; off += size; continue }
                let a = try r.bytes(at: off + header, count: Int(size - header))
                guard let kids = children(a, 0, a.count) else { ix.moovProblem = true; off += size; continue }
                var trex: [UInt32: UInt32] = [:]
                for k in kids {
                    if k.type == "trak" { ix.tracks.append(parseTrack(a, k.start, k.end)) }
                    if k.type == "mvex", let ex = children(a, k.start, k.end) {
                        for x in ex where x.type == "trex" && x.end - x.start >= 24 {
                            trex[a.be32(x.start + 4)] = a.be32(x.start + 16)
                        }
                    }
                }
                for t in ix.tracks { t.trexSize = trex[t.id] ?? 0 }
            }
            off += size
        }
        return ix
    }

    /// Frame positions inside one movie fragment ('moof').
    private static func fragmentSpans(_ r: TimedReader, offset: Int64, size: Int64, tracks: [Track], into out: inout [Span]) throws -> Bool {
        guard size < 64 << 20 else { return false }
        let a = try r.bytes(at: offset + 8, count: Int(size - 8))
        guard let kids = children(a, 0, a.count) else { return false }
        for traf in kids where traf.type == "traf" {
            guard let parts = children(a, traf.start, traf.end) else { return false }
            var trackIndex = -1
            var base = offset
            var defaultSize: UInt32 = 0
            var cursor: Int64 = -1
            for p in parts {
                if p.type == "tfhd", p.end - p.start >= 8 {
                    let flags = a.be32(p.start) & 0xFF_FFFF
                    let id = a.be32(p.start + 4)
                    trackIndex = tracks.firstIndex { $0.id == id } ?? -1
                    var q = p.start + 8
                    if flags & 0x1 != 0, q + 8 <= p.end { base = Int64(bitPattern: a.be64(q)); q += 8 }
                    if flags & 0x2 != 0 { q += 4 }
                    if flags & 0x8 != 0 { q += 4 }
                    if flags & 0x10 != 0, q + 4 <= p.end { defaultSize = a.be32(q) }
                    if trackIndex >= 0 && defaultSize == 0 { defaultSize = tracks[trackIndex].trexSize }
                }
                if p.type == "trun", trackIndex >= 0, p.end - p.start >= 8 {
                    let flags = a.be32(p.start) & 0xFF_FFFF
                    let count = Int(a.be32(p.start + 4))
                    var q = p.start + 8
                    if flags & 0x1 != 0, q + 4 <= p.end {
                        cursor = base + Int64(Int32(bitPattern: a.be32(q)))
                        q += 4
                    } else if cursor < 0 {
                        cursor = base
                    }
                    if flags & 0x4 != 0 { q += 4 }
                    let t = tracks[trackIndex]
                    for _ in 0..<count {
                        if flags & 0x100 != 0 { q += 4 }
                        var s = defaultSize
                        if flags & 0x200 != 0 { guard q + 4 <= p.end else { return false }; s = a.be32(q); q += 4 }
                        if flags & 0x400 != 0 { q += 4 }
                        if flags & 0x800 != 0 { q += 4 }
                        out.append(Span(offset: cursor, size: Int64(s), track: trackIndex, sample: t.fragmentSamples, frame: t.isVideo))
                        t.fragmentSamples += 1
                        cursor += Int64(s)
                    }
                }
            }
        }
        return true
    }

    // MARK: frame checks

    private enum FrameFault { case zeros, shape, pattern }
    private static let uncompressed: Set<String> = ["raw ", "2vuy", "v210", "yuv2", "v216", "v308", "v408", "v410", "b64a",
                                                     "b48r", "r210", "R10k", "BGRA", "RGBA", "ARGB", "yuvs", "y420"]

    /// Checks one compressed frame. Nil when it looks right.
    private static func checkFrame(_ p: UnsafeRawBufferPointer, _ t: Track) -> FrameFault? {
        let n = p.count
        if n == 0 { return .shape }
        if proRes[t.codec] != nil {
            guard n >= 20 else { return .shape }
            let size = Int(p[0]) << 24 | Int(p[1]) << 16 | Int(p[2]) << 8 | Int(p[3])
            guard p[4] == 0x69, p[5] == 0x63, p[6] == 0x70, p[7] == 0x66 else {        // "icpf"
                return isAllZero(p) || longestZeroRun(p).length >= n / 2 ? .zeros : .shape
            }
            guard size <= n, size >= 20 else { return .shape }
            let header = Int(p[8]) << 8 | Int(p[9])
            guard header >= 20, header < size else { return .shape }
            let w = Int(p[16]) << 8 | Int(p[17]), h = Int(p[18]) << 8 | Int(p[19])
            if t.width > 0 && t.height > 0 && (w != t.width || h != t.height) { return .shape }
            // Real ProRes data never holds long runs of zeros; damaged copies do.
            if longestZeroRun(UnsafeRawBufferPointer(rebasing: p[8..<size])).length >= 8192 { return .zeros }
            return nil
        }
        if t.nalLength > 0 {
            let L = t.nalLength
            var i = 0
            while i < n {
                guard i + L <= n else { return .shape }
                var len = 0
                for k in 0..<L { len = len << 8 | Int(p[i + k]) }
                if len == 0 {
                    // Trailing padding is tolerated; a zero length with data after it is not.
                    if i > 0 && isAllZero(UnsafeRawBufferPointer(rebasing: p[i..<n])) && n - i <= 64 { return nil }
                    return isAllZero(UnsafeRawBufferPointer(rebasing: p[i..<n])) ? .zeros : .shape
                }
                let s = i + L, e = s + len
                guard e <= n else { return .shape }
                let h0 = p[s]
                if h0 & 0x80 != 0 { return .shape }                      // forbidden_zero_bit
                if t.hevc {
                    guard len >= 2, p[s + 1] & 0x07 != 0 else { return .shape }   // nuh_temporal_id_plus1
                }
                // Byte patterns the codec never allows inside a unit (00 00 00 / 01 / 02).
                var run = 0
                var k = s
                var pattern = false
                while k < e {
                    if p[k] == 0 {
                        run += 1
                        if run >= 512 { return .zeros }
                    } else {
                        if run >= 3 || (run == 2 && p[k] <= 2) { pattern = true }
                        run = 0
                    }
                    k += 1
                }
                if run >= 64 { return .zeros }
                if pattern { return .pattern }
                i = e
            }
            return nil
        }
        if t.codec == "mjpa" || t.codec == "jpeg" {
            guard n >= 4, p[0] == 0xFF, p[1] == 0xD8 else { return isAllZero(p) ? .zeros : .shape }
            return nil
        }
        if t.codec == "AVdn" || t.codec == "AVdh" {
            if isAllZero(p) { return .zeros }
            return longestZeroRun(p).length >= 65_536 ? .zeros : nil
        }
        return n >= 1024 && !uncompressed.contains(t.codec) && isAllZero(p) ? .zeros : nil
    }

    // MARK: QuickTime / MP4

    static func bmff(_ r: TimedReader, ext: String, options: CheckOptions, progress: CheckProgress,
                     keepGoing: @escaping () -> Bool) throws -> IntegrityFinding {
        progress.set(activity: "Reading the index", format: ext.uppercased())
        let ix = try readIndex(r)
        let isImage = imageBrands.contains(ix.brand) || (!ix.moovFound && ix.compatible.contains { imageBrands.contains($0) })
        if isImage {
            if let cut = ix.cutBox {
                return IntegrityFinding(verdict: .damaged, format: ext.uppercased(), method: "Structure checked",
                                        detail: "Cut off: \(Fmt.bytes(cut.missing)) missing from the end.", damageOffset: r.size)
            }
            return try IntegrityChecker.image(r, ext: ext, progress: progress, keepGoing: keepGoing)
        }
        var shape = label(ix.tracks, ext: ext, brand: ix.brand)
        progress.set(format: shape)
        var problems: [String] = []
        var damaged = false
        var firstOffset: Int64?
        let video = ix.tracks.first { $0.isVideo }

        if !ix.moovFound {
            var why = ix.fragmented
                ? "Its index ('moov') is missing, so players can't open it."
                : "No index ('moov'): the recording stopped before the file was finished. Players can't open it, though the picture data is still inside."
            if let z = ix.zeroTail { why += " Everything from \(whereIn(z)) on is zeros." }
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Index checked", detail: why,
                                    damageOffset: ix.zeroTail ?? r.size)
        }
        if ix.moovProblem {
            return IntegrityFinding(verdict: .damaged, format: shape, method: "Index checked",
                                    detail: ix.cutBox?.type == "moov" ? "Cut off inside its index, so players can't open it." : "Its index is damaged, so players can't open it.",
                                    damageOffset: ix.boxes.first { $0.type == "moov" }?.offset)
        }
        if let b = ix.structureBreak {
            damaged = true
            firstOffset = b
            problems.append("The file's structure breaks \(whereIn(b)) (\(Int(Double(b) / Double(max(1, r.size)) * 100))% in).")
        }

        var spanList: [Span] = []
        for (i, t) in ix.tracks.enumerated() { spans(for: t, index: i, into: &spanList) }
        if ix.fragmented {
            for b in ix.boxes where b.type == "moof" {
                guard keepGoing() else { break }
                if !(try fragmentSpans(r, offset: b.offset, size: b.size, tracks: ix.tracks, into: &spanList)) {
                    problems.append("A movie fragment's index is damaged (\(whereIn(b.offset))).")
                    damaged = true
                    firstOffset = firstOffset ?? b.offset
                }
            }
        }
        if ix.tracks.contains(where: { $0.tableProblem }) {
            problems.append("Part of the frame index is inconsistent.")
            damaged = true
        }
        if let v = video, v.timedSamples > 0, v.sampleCount > 0, v.timedSamples != v.sampleCount, !ix.fragmented {
            problems.append("The frame timing table and the frame list disagree (\(v.timedSamples) vs \(v.sampleCount)).")
        }
        let external = ix.tracks.contains { $0.external }

        // Frames that point past the end of the file.
        var outside: [Int: (count: Int, first: Int)] = [:]
        var inside: [Span] = []
        inside.reserveCapacity(spanList.count)
        for s in spanList {
            if s.offset < 0 || s.offset + s.size > r.size {
                let o = outside[s.track] ?? (0, s.sample)
                outside[s.track] = (o.count + 1, min(o.first, s.sample))
            } else if s.size > 0 {
                inside.append(s)
            }
        }
        inside.sort { $0.offset < $1.offset }

        // Read every frame in order, in large pieces.
        let frameTotal = inside.filter { $0.frame }.count
        var framesDone = 0
        var bad: [(sample: Int, track: Int, offset: Int64, fault: FrameFault)] = []
        var framesPerTrack: [Int: Int] = [:]
        var faultsPerTrack: [Int: [FrameFault: Int]] = [:]
        var unreadable: Int64?
        let cap = 64 << 20
        var bufSize = 16 << 20
        var buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16384)
        defer { buf.deallocate() }
        let checksFrames = ix.tracks.contains { $0.isVideo && (proRes[$0.codec] != nil || $0.nalLength > 0 || ["mjpa", "jpeg", "AVdn", "AVdh"].contains($0.codec)) }
        progress.set(activity: frameTotal > 0 ? "Parsing frames" : "Reading media")
        var i = 0
        while i < inside.count {
            guard keepGoing() else { break }
            let start = inside[i].offset
            var end = start + inside[i].size
            var j = i + 1
            while j < inside.count {
                let s = inside[j]
                if s.offset + s.size - start > Int64(cap) || s.offset - end > 4 << 20 { break }
                end = max(end, s.offset + s.size)
                j += 1
            }
            let want = Int(end - start)
            if want > bufSize {
                buf.deallocate()
                bufSize = want
                buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16384)
            }
            do {
                let got = try r.read(into: buf, at: start, count: want)
                if got < want { unreadable = unreadable ?? start + Int64(got) }
                let window = UnsafeRawBufferPointer(start: buf, count: got)
                for k in i..<j {
                    let s = inside[k]
                    guard s.frame else { continue }
                    framesDone += 1
                    let a = Int(s.offset - start)
                    guard a + Int(s.size) <= got else { continue }
                    framesPerTrack[s.track, default: 0] += 1
                    if let fault = checkFrame(UnsafeRawBufferPointer(rebasing: window[a..<(a + Int(s.size))]), ix.tracks[s.track]) {
                        faultsPerTrack[s.track, default: [:]][fault, default: 0] += 1
                        if bad.count < 20_000 { bad.append((s.sample, s.track, s.offset, fault)) }
                    }
                }
            } catch let e as ReadFailure {
                unreadable = unreadable ?? e.offset
                framesDone += inside[i..<j].filter { $0.frame }.count
            }
            progress.set(done: end, activity: frameTotal > 0 && checksFrames
                         ? "Parsing frames \(Fmt.count(framesDone)) of \(Fmt.count(frameTotal))" : "Reading media")
            i = j
        }

        if let u = unreadable {
            damaged = true
            firstOffset = min(firstOffset ?? u, u)
            problems.insert("The drive couldn't read part of it (\(whereIn(u))). The disk or connection may be failing.", at: 0)
        }
        for (ti, o) in outside.sorted(by: { $0.key < $1.key }) {
            let t = ix.tracks[ti]
            damaged = true
            firstOffset = min(firstOffset ?? r.size, r.size)
            let total = max(t.sampleCount, t.fragmentSamples)
            if t.isVideo {
                var s = "Cut off: \(Fmt.count(o.count)) of \(Fmt.count(total)) frames point past the end of the file."
                if let sec = t.time(ofSample: o.first) { s += " It plays until about \(clockTime(sec))." }
                problems.append(s)
            } else if video == nil || outside[ix.tracks.firstIndex { $0 === video } ?? -1] == nil {
                problems.append("Cut off: the end of the \(t.handler == "soun" ? "sound" : "data") is missing.")
            }
        }
        // A rule tripped by (nearly) every frame says more about how this file was written than about
        // damage: real damage is local. Those faults are dropped and the file is called out, not condemned.
        var oddWriter = false
        for (track, faults) in faultsPerTrack {
            let frames = max(1, framesPerTrack[track] ?? 1)
            for (fault, count) in faults where fault != .zeros && count * 10 >= frames * 9 && frames >= 10 {
                bad.removeAll { $0.track == track && $0.fault == fault }
                oddWriter = true
            }
            if let p = faults[.pattern], p * 2 >= frames {
                bad.removeAll { $0.track == track && $0.fault == .pattern }
            }
        }
        let badCount = bad.count
        if oddWriter && badCount == 0 {
            problems.append("Every frame is laid out in a way Stowmap doesn't expect, so the frames couldn't be judged. Turn on full decoding to test playback.")
        }
        if badCount > 0 {
            damaged = true
            bad.sort { $0.offset < $1.offset }
            let first = bad[0]
            firstOffset = min(firstOffset ?? first.offset, first.offset)
            let t = ix.tracks[first.track]
            let zeros = bad.allSatisfy { $0.fault == .zeros }
            let when = t.time(ofSample: first.sample).map { "at \(clockTime($0))" } ?? "at frame \(Fmt.count(first.sample + 1))"
            if badCount == 1 {
                problems.append("1 frame is \(zeros ? "zeros" : "damaged") \(when) (\(whereIn(first.offset))).")
            } else {
                let last = bad.last!
                let range = last.track == first.track && last.sample - first.sample + 1 == badCount
                    ? "Frames \(Fmt.count(first.sample + 1))–\(Fmt.count(last.sample + 1))" : "\(Fmt.count(badCount)) frames"
                problems.append("\(range) are \(zeros ? "zeros" : "damaged"), the first \(when) (\(whereIn(first.offset))).")
            }
        }
        if let cut = ix.cutBox, cut.type != "moov", outside.isEmpty {
            damaged = true
            problems.append("Cut off: \(Fmt.bytes(cut.missing)) missing from the end.")
            firstOffset = firstOffset ?? r.size
        }

        var method = checksFrames ? "Every frame parsed" : "Every frame's position checked"
        if external { method = "Reference movie: frames in other files weren't checked" }

        // Optional: play every frame through macOS's decoders.
        if options.decode, keepGoing(), video != nil, unreadable == nil {
            progress.set(activity: "Decoding frames")
            if let decodeProblem = decodeVideo(r.path, codec: video?.codec ?? "", expected: video.map { max($0.sampleCount, $0.fragmentSamples) } ?? 0,
                                               progress: progress, size: r.size, keepGoing: keepGoing) {
                if decodeProblem.fatal { damaged = true }
                problems.append(decodeProblem.text)
            } else {
                method += ", every frame decoded"
            }
        }
        if !keepGoing() {
            return IntegrityFinding(verdict: .readable, format: shape, method: "Stopped before the end")
        }
        if let v = video, v.width == 0, !v.codec.isEmpty { shape = label(ix.tracks, ext: ext, brand: ix.brand) }
        if problems.isEmpty {
            return IntegrityFinding(verdict: external ? .readable : .good, format: shape, method: method)
        }
        return IntegrityFinding(verdict: damaged ? .damaged : .suspect, format: shape, method: method,
                                detail: problems.joined(separator: " "), damageOffset: firstOffset)
    }

    /// Decodes every video frame. Nil when playback reached the end cleanly.
    /// The decoder's own output format for a codec, so frames aren't converted after decoding.
    private static func nativeFormat(_ codec: String, track: AVAssetTrack) -> OSType {
        switch codec {
        case "avc1", "avc3":
            return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case "hvc1", "hev1", "dvh1", "dvhe":
            // 10-bit HEVC decodes to 10-bit planes; 8-bit to 8-bit.
            var bits = 8
            if let desc = (track.formatDescriptions.first as CFTypeRef?).map({ $0 as! CMFormatDescription }),
               let b = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int {
                bits = b
            }
            return bits > 8 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        case "apch", "apcn", "apcs", "apco":
            return kCVPixelFormatType_422YpCbCr16
        case "ap4h", "ap4x":
            return kCVPixelFormatType_4444AYpCbCr16
        default:
            return kCVPixelFormatType_32BGRA
        }
    }

    private static func decodeVideo(_ path: String, codec: String, expected: Int, progress: CheckProgress, size: Int64,
                                    keepGoing: () -> Bool) -> (text: String, fatal: Bool)? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        guard let reader = try? AVAssetReader(asset: asset) else {
            return ("macOS couldn't open it for playback.", true)
        }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: nativeFormat(codec, track: track),
        ])
        out.alwaysCopiesSampleData = false
        guard reader.canAdd(out) else { return ("macOS has no decoder for this format, so playback wasn't tested.", false) }
        reader.add(out)
        guard reader.startReading() else {
            return ("macOS couldn't start playback: \(reader.error?.localizedDescription ?? "unknown error").", true)
        }
        var frames = 0
        var last = 0.0
        var lastDuration = 0.0
        while keepGoing(), let sample = out.copyNextSampleBuffer() {
            if CMSampleBufferGetNumSamples(sample) > 0 { frames += 1 }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if pts.isFinite && pts > last { last = pts }
            let d = CMSampleBufferGetDuration(sample).seconds
            if d.isFinite && d > 0 { lastDuration = d }
            if frames % 24 == 0 {
                progress.set(activity: "Decoding frame \(Fmt.count(frames))\(expected > 0 ? " of about \(Fmt.count(expected))" : "")")
            }
        }
        if !keepGoing() { reader.cancelReading(); return nil }
        if reader.status == .failed {
            return ("Playback fails at about \(clockTime(last)): \(reader.error?.localizedDescription ?? "decoder error").", true)
        }
        // Judge by time, not by frame count: files hold frames that are never shown (trimmed handles,
        // encoder priming), so counts rarely match. Playback has to reach the clip's own end, give or take a second.
        let range = track.timeRange
        let end = CMTimeRangeGetEnd(range).seconds
        let reached = last + lastDuration
        if end.isFinite && end > 2 && frames > 0 && reached + 1.0 < end {
            return ("Playback stops at about \(clockTime(reached)) of \(clockTime(end)).", true)
        }
        return nil
    }

    // MARK: MXF

    static func mxf(_ r: TimedReader, progress: CheckProgress, keepGoing: () -> Bool) throws -> IntegrityFinding {
        progress.set(activity: "Walking every packet", format: "MXF")
        let prefix: [UInt8] = [0x06, 0x0E, 0x2B, 0x34]
        let partition: [UInt8] = [0x06, 0x0E, 0x2B, 0x34, 0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01]
        // Up to 64 KB of "run-in" may come before the header partition.
        let head = try r.bytes(at: 0, count: 65_536 + 16)
        var start: Int64 = -1
        var k = 0
        while k + partition.count <= head.count {
            if head.has(partition, at: k) { start = Int64(k); break }
            k += 1
        }
        guard start >= 0 else {
            return IntegrityFinding(verdict: .damaged, format: "MXF", method: "Structure checked",
                                    detail: "It doesn't start the way an MXF file must; the start of the file is damaged.", damageOffset: 0)
        }
        var next = start
        var footer = false
        var packets = 0
        var broken: Int64?
        let window = 16 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: window, alignment: 16384)
        defer { buf.deallocate() }
        var ws = start
        while ws < r.size && broken == nil {
            guard keepGoing() else { break }
            let n = try r.read(into: buf, at: ws, count: Int(min(Int64(window), r.size - ws)))
            if n == 0 { break }
            let we = ws + Int64(n)
            let atEnd = we >= r.size
            let p = UnsafeRawBufferPointer(start: buf, count: n)
            while next < we {
                let need: Int64 = 16 + 9
                if next + need > we && !atEnd { break }          // read the key whole in the next window
                let i = Int(next - ws)
                if next + 17 > we {                                // fewer than 17 bytes left in the file
                    if !isAllZero(UnsafeRawBufferPointer(rebasing: p[i..<n])) { broken = next }
                    next = we
                    break
                }
                guard p[i] == prefix[0], p[i + 1] == prefix[1], p[i + 2] == prefix[2], p[i + 3] == prefix[3] else {
                    broken = next
                    break
                }
                if p[i + 4] == 0x02 && p[i + 5] == 0x05 && p[i + 12] == 0x01 && p[i + 8] == 0x0D && p[i + 13] == 0x04 { footer = true }
                let b = p[i + 16]
                var len: Int64 = 0
                var lenBytes = 1
                if b < 0x80 {
                    len = Int64(b)
                } else {
                    let count = Int(b & 0x7F)
                    guard count >= 1, count <= 8, i + 17 + count <= n else { broken = next; break }
                    for q in 0..<count { len = len << 8 | Int64(p[i + 17 + q]) }
                    lenBytes = 1 + count
                    guard len >= 0 else { broken = next; break }
                }
                packets += 1
                next += 16 + Int64(lenBytes) + len
            }
            progress.set(done: we, activity: "Walking every packet (\(Fmt.count(packets)))")
            // Continue from the next key if it starts in this window, so it is never split.
            ws = next < we ? next : we
        }
        if !keepGoing() { return IntegrityFinding(verdict: .readable, format: "MXF", method: "Stopped before the end") }
        if let b = broken {
            return IntegrityFinding(verdict: .damaged, format: "MXF", method: "Every packet walked",
                                    detail: "The file's structure breaks \(whereIn(b)) (\(Int(Double(b) / Double(max(1, r.size)) * 100))% in).",
                                    damageOffset: b)
        }
        if next > r.size {
            return IntegrityFinding(verdict: .damaged, format: "MXF", method: "Every packet walked",
                                    detail: "Cut off: the last packet runs \(Fmt.bytes(next - r.size)) past the end of the file.",
                                    damageOffset: r.size)
        }
        if !footer {
            return IntegrityFinding(verdict: .suspect, format: "MXF", method: "Every packet walked",
                                    detail: "No footer: the recording may have stopped early. Most apps still open it.")
        }
        return .good("MXF", "Every packet walked, footer present")
    }
}
