import Foundation
import CoreImage
import ImageIO

// JPEGs from raw photos, paired with Resolve proxies: the same "folder beside the original" idea.
//
//     /Card/DCIM/100MSDCF/DSC0001.ARW            the raw photo
//     /Card/DCIM/100MSDCF/JPEG/DSC0001.jpg       its JPEG
//
//  - Decoded with Core Image's raw engine (CIRAWFilter, macOS 12+), the same one Photos and Preview use,
//    with the camera's own defaults: as-shot white balance, default exposure and boost, lens correction
//    where macOS has a profile for the lens. Cameras macOS doesn't know yet are noted and skipped.
//  - The picture is turned upright (the raw's orientation is applied to the pixels) and the JPEG is tagged
//    "up", so every viewer shows it the same way.
//  - EXIF, TIFF (make, model, dates), GPS and IPTC are copied from the raw. A thumbnail is embedded.
//  - Sizes: full, or the long edge at 3840 (4K) or 2048 (2K). Smaller photos are never enlarged.
//  - Never overwrites. Each JPEG carries an extended attribute naming the raw it came from (name, size and
//    date), so a second run reports "already had a JPEG". In a JPEG folder beside the raw, a JPEG of the same
//    name with no such tag is taken to be an earlier export of the same photo and left alone. A different
//    photo's JPEG with the same name (two cards with DSC0001, or a chosen folder) gets " 2", " 3"...
//  - The raw files are only ever opened for reading. Each JPEG is written under a temporary name and renamed
//    once complete; partial files are removed on failure or when stopped. JPEG folders made by a run that
//    ends up empty are removed again.
//  - A folder of CinemaDNG frames (a video clip, not photos) is skipped with one note.

struct PhotoSettings: Sendable, Codable, Equatable, DefaultConstructible {
    enum Size: String, CaseIterable, Identifiable, Sendable, Codable {
        case full, uhd, hd
        var id: String { rawValue }
        var title: String {
            switch self {
            case .full: return "Full size"
            case .uhd: return "4K (3840 long edge)"
            case .hd: return "2K (2048 long edge)"
            }
        }
        var short: String {
            switch self {
            case .full: return "full size"
            case .uhd: return "4K"
            case .hd: return "2K"
            }
        }
        /// The long edge in pixels, nil for full size.
        var longEdge: Int? {
            switch self {
            case .full: return nil
            case .uhd: return 3840
            case .hd: return 2048
            }
        }
    }

    enum ColorSpace: String, CaseIterable, Identifiable, Sendable, Codable {
        case sRGB, displayP3
        var id: String { rawValue }
        var title: String { self == .sRGB ? "sRGB" : "Display P3" }
        var cgName: CFString { self == .sRGB ? CGColorSpace.sRGB : CGColorSpace.displayP3 }
    }

    static let qualities: [Double] = [0.8, 0.9, 0.95, 1.0]
    static func qualityTitle(_ q: Double) -> String { "Quality \(Int((q * 100).rounded()))" }

    var enabled = false
    var size: Size = .full
    var quality = 0.9
    var color: ColorSpace = .sRGB
    var outputFolder: String?       // nil: a JPEG folder beside each raw photo

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        size = (try? c.decodeIfPresent(Size.self, forKey: .size)) ?? .full
        let q = (try? c.decodeIfPresent(Double.self, forKey: .quality)) ?? 0.9
        quality = Self.qualities.min { abs($0 - q) < abs($1 - q) } ?? 0.9
        color = (try? c.decodeIfPresent(ColorSpace.self, forKey: .color)) ?? .sRGB
        let f = (try? c.decodeIfPresent(String.self, forKey: .outputFolder)) ?? nil
        outputFolder = (f?.isEmpty ?? true) ? nil : f
    }

    /// "4K, quality 90, sRGB"
    var summary: String {
        var s = "\(size.short.prefix(1).uppercased())\(size.short.dropFirst()), quality \(Int((quality * 100).rounded()))"
        if color != .sRGB { s += ", \(color.title)" }
        return s
    }
}

/// Types with a plain `init()`, so a missing coded value can fall back to it (see `DefaultIfMissing`).
protocol DefaultConstructible { init() }

/// A Codable property that decodes as its type's `init()` when the key is missing or unreadable, so files
/// written before the property existed (offload presets) still load. Encodes as the plain value.
@propertyWrapper
struct DefaultIfMissing<Value: Codable & Sendable & DefaultConstructible>: Codable, Sendable {
    var wrappedValue: Value
    init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Value.self) }
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(wrappedValue)
    }
}

extension KeyedDecodingContainer {
    func decode<V>(_ type: DefaultIfMissing<V>.Type, forKey key: Key) throws -> DefaultIfMissing<V>
        where V: Codable & Sendable & DefaultConstructible {
        (try? decodeIfPresent(type, forKey: key)) ?? DefaultIfMissing(wrappedValue: V())
    }
}

struct PhotoResult: Identifiable, Sendable {
    enum Outcome: Sendable { case made, alreadyHad, unsupported, failed, stopped, skipped }
    let id = UUID()
    let raw: String                 // the raw photo (or, for .skipped, the CinemaDNG folder)
    let outcome: Outcome
    let note: String
    var jpeg: String?               // the JPEG made or found
    var name: String { (raw as NSString).lastPathComponent }
}

/// Renders JPEGs from raw photos, a few at a time. `run` blocks; call it off the main thread.
final class PhotoMaker: @unchecked Sendable {
    struct Progress: Sendable {
        var listing = true          // still looking for photos
        var done = 0                // photos finished
        var count = 0               // photos in total
        var name = ""               // the photo most recently started
        var overall = 0.0
    }

    /// Raw still formats. DNG covers Apple ProRAW, Leica, Pentax, Ricoh, DJI and converted files.
    static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "crw", "nef", "nrw", "arw", "sr2", "srf", "raf", "orf",
                                              "rw2", "pef", "srw", "3fr", "fff", "iiq", "x3f", "gpr", "erf", "mos",
                                              "mrw", "rwl", "dcr", "kdc"]
    static let folderName = "JPEG"
    static let partialSuffix = ".stowmap-partial"
    static let sourceAttribute = "com.stowmap.photo-source"
    static let unsupportedNote = "macOS can't decode this camera's raw files yet"
    /// A folder with at least this many numbered DNG frames sharing one name is a CinemaDNG clip.
    static let cinemaDNGFrames = 24

    let settings: PhotoSettings
    private let lock = NSLock()
    private var cancelled = false
    private var state = Progress()
    private var done: [PhotoResult] = []
    private var taken = Set<String>()           // JPEG names claimed by renders in flight
    private var madeFolders = Set<String>()     // JPEG folders this run created

    init(settings: PhotoSettings) {
        self.settings = settings
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    var progress: Progress { lock.lock(); defer { lock.unlock() }; return state }
    /// What has finished so far, in the order it finished.
    var results: [PhotoResult] { lock.lock(); defer { lock.unlock() }; return done }

    private func update(_ change: (inout Progress) -> Void) {
        lock.lock(); change(&state); lock.unlock()
    }

    /// One shared context: Core Image contexts are thread-safe, and intermediates aren't kept between photos.
    static let context = CIContext(options: [.cacheIntermediates: false])

    /// 2–4 renders at once: half the processors, and no more than one per 4 GB of memory (a 100 MP raw
    /// takes well over a gigabyte while it's being developed).
    static var workerCount: Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let gb = Int(ProcessInfo.processInfo.physicalMemory / (1 << 30))
        return max(2, min(4, cores / 2, gb / 4))
    }

    // MARK: paths

    static func isRaw(_ path: String) -> Bool {
        rawExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// Where a raw photo's JPEG goes: the chosen folder, or a JPEG folder beside it.
    static func outputFolder(for raw: String, settings: PhotoSettings) -> String {
        if let f = settings.outputFolder { return f }
        return ((raw as NSString).deletingLastPathComponent as NSString).appendingPathComponent(folderName)
    }

    /// "<name>|<bytes>|<modified seconds>", the tag a JPEG carries to say which raw it came from.
    static func signature(of raw: String) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: raw),
              let size = (a[.size] as? NSNumber)?.int64Value else { return nil }
        let modified = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\((raw as NSString).lastPathComponent)|\(size)|\(Int64(modified.rounded()))"
    }

    static func readTag(_ path: String) -> String? {
        let n = getxattr(path, sourceAttribute, nil, 0, 0, 0)
        guard n > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: n)
        let got = getxattr(path, sourceAttribute, &buf, n, 0, 0)
        guard got > 0 else { return nil }
        return String(decoding: buf.prefix(got), as: UTF8.self)
    }

    @discardableResult
    static func writeTag(_ tag: String, to path: String) -> Bool {
        let bytes = Array(tag.utf8)
        return setxattr(path, sourceAttribute, bytes, bytes.count, 0, 0) == 0
    }

    enum NameChoice: Equatable {
        case write(String)          // a free name to write to
        case alreadyHad(String)     // this photo's JPEG is already there
    }

    /// Picks the JPEG's name in `folder`: "<base>.jpg", or "<base> 2.jpg" and on when a different photo's JPEG
    /// has the name. `beside` says the folder is the raw's own JPEG folder (an untagged JPEG there of the same
    /// name counts as this photo's). `taken` holds names other renders have claimed but not written yet.
    static func chooseName(for raw: String, in folder: String, beside: Bool, signature: String?,
                           taken: Set<String>) -> NameChoice {
        let fm = FileManager.default
        let base = ((raw as NSString).lastPathComponent as NSString).deletingPathExtension
        for n in 1...999 {
            let path = (folder as NSString).appendingPathComponent(n == 1 ? base + ".jpg" : "\(base) \(n).jpg")
            if taken.contains(path) { continue }
            guard fm.fileExists(atPath: path) else { return .write(path) }
            let tag = readTag(path)
            if let tag, let signature, tag == signature { return .alreadyHad(path) }
            if tag == nil && beside && n == 1 { return .alreadyHad(path) }
        }
        return .write((folder as NSString).appendingPathComponent("\(base) \(UUID().uuidString.prefix(6)).jpg"))
    }

    /// The JPEG's pixel size: the long edge limited to `size` (never enlarged), aspect kept.
    static func outputSize(width: Int, height: Int, size: PhotoSettings.Size) -> (width: Int, height: Int) {
        guard let edge = size.longEdge, max(width, height) > edge, width > 0, height > 0 else { return (width, height) }
        let scale = Double(edge) / Double(max(width, height))
        if width >= height { return (edge, max(1, Int((Double(height) * scale).rounded()))) }
        return (max(1, Int((Double(width) * scale).rounded())), edge)
    }

    // MARK: listing

    struct Found: Sendable {
        var photos: [String] = []
        var sequences: [String] = []    // folders of CinemaDNG frames, skipped
    }

    /// Raw photos under the roots (a root may also be a single file). JPEG and Proxy folders, hidden files and
    /// packages are skipped, and so are folders of CinemaDNG frames.
    static func photos(under roots: [String], keepGoing: () -> Bool) -> Found {
        let fm = FileManager.default
        var byFolder: [String: [String]] = [:]
        var order: [String] = []
        var seen = Set<String>()
        func consider(_ path: String) {
            let name = (path as NSString).lastPathComponent
            if name.hasPrefix(".") || name.hasSuffix(partialSuffix) || !isRaw(path) { return }
            guard seen.insert(path).inserted else { return }
            let folder = (path as NSString).deletingLastPathComponent
            if byFolder[folder] == nil { order.append(folder) }
            byFolder[folder, default: []].append(path)
        }
        func skipped(_ name: String) -> Bool {
            name.caseInsensitiveCompare(folderName) == .orderedSame || name.caseInsensitiveCompare("Proxy") == .orderedSame
        }
        for root in roots {
            var isDir: ObjCBool = false
            guard keepGoing(), fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { consider(root); continue }
            if skipped((root as NSString).lastPathComponent) { continue }
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
            guard let walker = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                             errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in walker {
                if !keepGoing() { break }
                let rv = try? url.resourceValues(forKeys: Set(keys))
                if rv?.isDirectory == true {
                    if skipped(url.lastPathComponent) { walker.skipDescendants() }
                    continue
                }
                if rv?.isRegularFile == true { consider(url.path) }
            }
        }
        var found = Found()
        for folder in order {
            let files = byFolder[folder] ?? []
            if isCinemaDNG(files) {
                found.sequences.append(folder)
            } else {
                found.photos += files
            }
        }
        found.photos.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return found
    }

    /// Many DNGs in one folder named "<same prefix>_000123.dng" (5 or more digits after a separator):
    /// the frames of a CinemaDNG clip. Photo cameras number with four digits (DSC_1234, DJI_0001) or with no
    /// separator (Leica L1004321).
    static func isCinemaDNG(_ files: [String]) -> Bool {
        var counts: [String: Int] = [:]
        for f in files {
            let name = (f as NSString).lastPathComponent
            guard (name as NSString).pathExtension.lowercased() == "dng" else { continue }
            let base = (name as NSString).deletingPathExtension
            let digits = base.reversed().prefix(while: { $0.isASCII && $0.isNumber }).count
            guard digits >= 5, digits < base.count else { continue }
            let prefix = base.dropLast(digits)
            guard let sep = prefix.last, sep == "_" || sep == "-" || sep == "." else { continue }
            counts[String(prefix), default: 0] += 1
        }
        return counts.values.contains { $0 >= cinemaDNGFrames }
    }

    // MARK: run

    /// Makes a JPEG of each photo, a few at a time. Returns one result per photo, in name order (photos not
    /// reached after a stop are left out), with a note for each CinemaDNG folder skipped.
    func run(_ found: Found) -> [PhotoResult] {
        let photos = found.photos
        lock.lock()
        for folder in found.sequences {
            done.append(PhotoResult(raw: folder, outcome: .skipped, note: "CinemaDNG frames from a video clip; no JPEGs made"))
        }
        state.listing = false
        state.count = photos.count
        state.done = 0
        state.overall = photos.isEmpty ? 1 : 0
        lock.unlock()

        if !photos.isEmpty {
            var next = 0
            let nextLock = NSLock()
            func take() -> Int? {
                nextLock.lock(); defer { nextLock.unlock() }
                guard next < photos.count else { return nil }
                next += 1
                return next - 1
            }
            DispatchQueue.concurrentPerform(iterations: min(Self.workerCount, photos.count)) { _ in
                while !self.isCancelled, let i = take() {
                    let raw = photos[i]
                    self.update { $0.name = (raw as NSString).lastPathComponent }
                    let r = autoreleasepool { self.makeOne(raw) }
                    self.lock.lock()
                    self.done.append(r)
                    self.state.done += 1
                    self.state.overall = Double(self.state.done) / Double(photos.count)
                    self.lock.unlock()
                }
            }
        }
        // JPEG folders this run made but left empty (every photo failed, or it was stopped) go again.
        lock.lock()
        let folders = madeFolders
        lock.unlock()
        let fm = FileManager.default
        for f in folders {
            if let left = try? fm.contentsOfDirectory(atPath: f), left.isEmpty { try? fm.removeItem(atPath: f) }
        }
        let skips = results.filter { $0.outcome == .skipped }
        let rest = results.filter { $0.outcome != .skipped }
            .sorted { $0.raw.localizedStandardCompare($1.raw) == .orderedAscending }
        return skips + rest
    }

    private func claim(_ raw: String, folder: String) -> NameChoice {
        let sig = Self.signature(of: raw)
        lock.lock(); defer { lock.unlock() }
        let choice = Self.chooseName(for: raw, in: folder, beside: settings.outputFolder == nil, signature: sig, taken: taken)
        if case .write(let p) = choice { taken.insert(p) }
        return choice
    }

    private func release(_ path: String) {
        lock.lock(); taken.remove(path); lock.unlock()
    }

    /// Makes the output folder if needed. Returns an error note, or nil.
    private func ensureFolder(_ folder: String) -> String? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: folder, isDirectory: &isDir) {
            return isDir.boolValue ? nil : "A file named \((folder as NSString).lastPathComponent) is in the way of the JPEG folder"
        }
        if settings.outputFolder != nil {
            let parent = (folder as NSString).deletingLastPathComponent
            guard fm.fileExists(atPath: parent) else { return "The chosen JPEG folder isn't available. Is its drive connected?" }
        }
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: false)
            lock.lock(); madeFolders.insert(folder); lock.unlock()
            return nil
        } catch {
            if fm.fileExists(atPath: folder) { return nil }          // another render made it a moment ago
            return "Couldn't make the JPEG folder (\(error.localizedDescription))"
        }
    }

    private func makeOne(_ raw: String) -> PhotoResult {
        if isCancelled { return PhotoResult(raw: raw, outcome: .stopped, note: "Stopped") }
        let folder = Self.outputFolder(for: raw, settings: settings)
        // Quick check before the slow part: a JPEG of this photo is already there.
        if case .alreadyHad(let p) = Self.chooseName(for: raw, in: folder, beside: settings.outputFolder == nil,
                                                     signature: Self.signature(of: raw), taken: []) {
            return PhotoResult(raw: raw, outcome: .alreadyHad, note: "already had a JPEG", jpeg: p)
        }
        let developed: (image: CIImage, width: Int, height: Int, properties: [String: Any])
        switch Self.develop(raw, size: settings.size) {
        case .success(let d): developed = d
        case .failure(let why): return PhotoResult(raw: raw, outcome: why.outcome, note: why.note)
        }
        if isCancelled { return PhotoResult(raw: raw, outcome: .stopped, note: "Stopped") }
        if let why = ensureFolder(folder) { return PhotoResult(raw: raw, outcome: .failed, note: why) }
        let final: String
        switch claim(raw, folder: folder) {
        case .alreadyHad(let p): return PhotoResult(raw: raw, outcome: .alreadyHad, note: "already had a JPEG", jpeg: p)
        case .write(let p): final = p
        }
        defer { release(final) }
        let temp = final + Self.partialSuffix
        let fm = FileManager.default
        if let why = Self.writeJPEG(developed.image, width: developed.width, height: developed.height,
                                    properties: developed.properties, settings: settings, to: temp) {
            try? fm.removeItem(atPath: temp)
            return PhotoResult(raw: raw, outcome: .failed, note: why)
        }
        if let sig = Self.signature(of: raw) { Self.writeTag(sig, to: temp) }
        if isCancelled {
            try? fm.removeItem(atPath: temp)
            return PhotoResult(raw: raw, outcome: .stopped, note: "Stopped")
        }
        do {
            try fm.moveItem(atPath: temp, toPath: final)       // fails rather than replace a file that appeared meanwhile
        } catch {
            try? fm.removeItem(atPath: temp)
            return PhotoResult(raw: raw, outcome: .failed, note: "Couldn't give the JPEG its name (\(error.localizedDescription))")
        }
        let renamed = (final as NSString).lastPathComponent
        let base = ((raw as NSString).lastPathComponent as NSString).deletingPathExtension
        var note = "\(developed.width) × \(developed.height)"
        if renamed != base + ".jpg" { note += ", saved as \(renamed) (another photo's JPEG has its name)" }
        return PhotoResult(raw: raw, outcome: .made, note: note, jpeg: final)
    }

    // MARK: develop and write

    struct Failure: Error {
        var outcome: PhotoResult.Outcome
        var note: String
    }

    /// Develops a raw photo with the camera's defaults, upright, at the chosen size. Also returns the raw's
    /// metadata to copy into the JPEG.
    static func develop(_ raw: String, size: PhotoSettings.Size)
        -> Result<(image: CIImage, width: Int, height: Int, properties: [String: Any]), Failure> {
        let url = URL(fileURLWithPath: raw)
        guard let filter = CIRAWFilter(imageURL: url) else {
            return .failure(Failure(outcome: .unsupported, note: unsupportedNote))
        }
        // Pixels come out as stored; the orientation is applied below so it's known exactly.
        let orientation = filter.orientation
        filter.orientation = .up
        if filter.isLensCorrectionSupported { filter.isLensCorrectionEnabled = true }
        let native = filter.nativeSize
        let nativeLong = max(native.width, native.height)
        var scale: CGFloat = 1
        if let edge = size.longEdge, nativeLong > CGFloat(edge) {
            scale = CGFloat(edge) / nativeLong
            filter.scaleFactor = Float(scale)
        }
        guard let out = filter.outputImage, native.width > 0, native.height > 0,
              !out.extent.isEmpty, !out.extent.isInfinite else {
            return .failure(Failure(outcome: .unsupported, note: unsupportedNote))
        }
        let image = out.oriented(orientation)
        let ext = image.extent
        guard !ext.isEmpty, !ext.isInfinite, ext.width >= 1, ext.height >= 1 else {
            return .failure(Failure(outcome: .unsupported, note: unsupportedNote))
        }
        // The decoder's scale is approximate (and may include the camera's crop), so the exact size is worked
        // out from the full-size equivalent.
        let fullW = Int((ext.width / scale).rounded()), fullH = Int((ext.height / scale).rounded())
        let target = outputSize(width: fullW, height: fullH, size: size)
        var props: [String: Any] = [:]
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, CGImageSourceGetPrimaryImageIndex(src), nil) as? [String: Any] {
            props = p
        }
        return .success((image, target.width, target.height, props))
    }

    /// Metadata kept in the JPEG: EXIF, TIFF, GPS and IPTC, with the orientation set to "up" (the pixels are
    /// already upright) and the pixel size updated.
    static func jpegProperties(from source: [String: Any], width: Int, height: Int, quality: Double) -> [String: Any] {
        var out: [String: Any] = [:]
        let keep = [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyIPTCDictionary, kCGImagePropertyExifAuxDictionary].map { $0 as String }
        for k in keep {
            if let d = source[k] as? [String: Any], !d.isEmpty { out[k] = d }
        }
        var tiff = out[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        out[kCGImagePropertyTIFFDictionary as String] = tiff
        var exif = out[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        exif[kCGImagePropertyExifPixelXDimension as String] = width
        exif[kCGImagePropertyExifPixelYDimension as String] = height
        out[kCGImagePropertyExifDictionary as String] = exif
        out[kCGImagePropertyOrientation as String] = 1
        out[kCGImageDestinationLossyCompressionQuality as String] = quality
        out[kCGImageDestinationEmbedThumbnail as String] = true
        return out
    }

    /// Renders `image` at exactly width × height in the chosen colour space and writes it as a JPEG with the
    /// source's metadata. Returns an error note, or nil when written.
    static func writeJPEG(_ image: CIImage, width: Int, height: Int, properties: [String: Any],
                          settings: PhotoSettings, to path: String) -> String? {
        guard width > 0, height > 0 else { return "The photo has no picture size" }
        var img = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let ext = img.extent
        if abs(ext.width - CGFloat(width)) > 0.5 || abs(ext.height - CGFloat(height)) > 0.5 {
            let sy = CGFloat(height) / ext.height
            let sx = CGFloat(width) / ext.width
            if let f = CIFilter(name: "CILanczosScaleTransform",
                                parameters: [kCIInputImageKey: img.clampedToExtent(),
                                             kCIInputScaleKey: sy,
                                             kCIInputAspectRatioKey: sx / sy]),
               let scaled = f.outputImage {
                img = scaled
            } else {
                img = img.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
        }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let space = CGColorSpace(name: settings.color.cgName),
              let cg = context.createCGImage(img.cropped(to: rect), from: rect, format: .RGBA8, colorSpace: space) else {
            return "Couldn't develop the picture"
        }
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.jpeg" as CFString, 1, nil) else {
            return "Couldn't create the JPEG file here"
        }
        let props = jpegProperties(from: properties, width: width, height: height, quality: settings.quality)
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return "Couldn't write the JPEG (is the drive full or read-only?)" }
        return nil
    }
}
