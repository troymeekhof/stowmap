import Foundation
import AppKit
import AVFoundation
import CoreMedia
import ImageIO

// Offload report: a designed PDF written into each destination after a copy. Page 1 is a complete
// summary (what was copied, where, how it was verified, what the footage is, a contact sheet and the
// start of the clip list); only a long clip list continues on further pages.
//
// Everything here runs off the main thread. Media is read from the first good destination (the card may
// already be out). Each file gets a time limit, and the whole analysis has a budget, so an odd file can
// slow the report down but never stop it.

enum OffloadReport {
    struct Input {
        var sources: [String]
        var destinations: [String]
        var destNames: [String]
        var options: TransferOptions
        var snapshot: TransferSnapshot
        var rows: [[(rel: String, size: Int64, hash: String, modified: Date)]]
        var finished = Date()
    }

    enum Kind { case video, still, audio }

    struct Clip {
        var rel: String
        var size: Int64
        var hash: String
        var kind: Kind
        var container: String
        var readable = true
        var analyzed = false
        var note: String?
        var codec: String?
        var bits: Int?
        var width = 0
        var height = 0
        var fps: Double?
        var duration: Double?
        var timecode: String?
        var channels = 0
        var sampleRate: Double = 0
        var audioBits = 0
        var dataRate: Double?          // bits per second
        var color: String?             // compact colour label, e.g. "S-Log3 / S-Gamut3.Cine"
        var colorInfo = ColorInfo()
        var camera: String?
        var cameraInfo: CameraInfo?    // body, lens and exposure settings (CameraMeta.swift)
        var thumb: CGImage?
        var look: LookOutcome = .untouched     // what the contact-sheet look did to the thumbnail (LookTransform.swift)

        var name: String { (rel as NSString).lastPathComponent }
    }

    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "mxf", "avi", "mts", "m2ts", "mkv", "3gp", "insv",
                                         "mpg", "mpeg", "braw", "r3d", "crm", "nev", "ari", "arx"]
    /// Camera raw video that macOS has no reader for; listed without opening it.
    static let opaqueExts: Set<String> = ["braw", "r3d", "crm", "nev", "ari", "arx"]
    static let stillExts: Set<String> = ["jpg", "jpeg", "heic", "heif", "png", "tif", "tiff", "dng", "arw", "cr2",
                                         "cr3", "nef", "nrw", "raf", "orf", "rw2", "srw", "pef", "gpr"]
    static let audioExts: Set<String> = ["wav", "bwf", "aif", "aiff", "mp3", "m4a", "aac", "caf", "flac"]

    static let maxAnalyzed = 400
    static let maxThumbs = 24
    static let perFileSeconds = 10.0
    static let totalSeconds = 150.0
    static let maxTableRows = 3000

    static func kind(of rel: String) -> Kind? {
        let ext = (rel as NSString).pathExtension.lowercased()
        if videoExts.contains(ext) { return .video }
        if stillExts.contains(ext) { return .still }
        if audioExts.contains(ext) { return .audio }
        return nil
    }

    // MARK: - Making the report

    /// Builds the report and writes it into every destination that is still good. Returns the paths written.
    /// Blocking; call from a background thread.
    static func make(_ input: Input, keepGoing: @escaping () -> Bool = { true }) -> [String] {
        let n = input.destinations.count
        guard n > 0 else { return [] }
        func alive(_ i: Int) -> Bool { i >= input.snapshot.destDead.count || input.snapshot.destDead[i] == nil }

        // Read the media from the destination that holds the most good files.
        var best = -1
        for i in 0..<n where alive(i) && i < input.rows.count {
            if best < 0 || input.rows[i].count > input.rows[best].count { best = i }
        }
        var files: [(rel: String, size: Int64, hash: String, modified: Date)] = []
        if best >= 0 {
            files = input.rows[best].sorted(by: { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending })
        }
        let root = best >= 0 ? input.destinations[best] : ""

        var clips: [Clip] = []
        for f in files {
            guard let k = kind(of: f.rel) else { continue }
            clips.append(Clip(rel: f.rel, size: f.size, hash: f.hash, kind: k,
                              container: (f.rel as NSString).pathExtension.uppercased()))
        }
        clips = analyzeAll(clips, root: root, keepGoing: keepGoing)
        guard keepGoing() else { return [] }

        let name = jobName(sources: input.sources)
        guard let pdf = render(input: input, name: name, files: files, clips: clips) else { return [] }
        guard keepGoing() else { return [] }

        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HHmm"
        let fileName = "\(safeFileName(name)) – Offload Report \(stamp.string(from: input.finished))"
        var written: [String] = []
        for i in 0..<n where alive(i) {
            if let p = save(pdf, into: input.destinations[i], name: fileName) { written.append(p) }
        }
        return written
    }

    /// "A001", "A001 and B002", "A001 and 3 more".
    static func jobName(sources: [String]) -> String {
        let names = sources.map { p -> String in
            let n = (p as NSString).lastPathComponent
            return n.isEmpty || n == "/" ? "Volume" : n
        }
        switch names.count {
        case 0: return "Copy"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names[0]) and \(names.count - 1) more"
        }
    }

    static func safeFileName(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        out = out.trimmingCharacters(in: .whitespacesAndNewlines)
        while out.hasPrefix(".") { out.removeFirst() }
        if out.isEmpty { out = "Copy" }
        if out.count > 80 { out = String(out.prefix(80)) }
        return out
    }

    /// Temp name first, then a move that never replaces anything ("… 2.pdf" if the name is taken).
    static func save(_ data: Data, into folder: String, name: String) -> String? {
        let fm = FileManager.default
        let tmp = TransferEngine.join(folder, ".\(UUID().uuidString).pdf.stowmap-partial")
        guard fm.createFile(atPath: tmp, contents: data) else { return nil }
        defer { try? fm.removeItem(atPath: tmp) }
        for k in 1...50 {
            let final = TransferEngine.join(folder, k == 1 ? "\(name).pdf" : "\(name) \(k).pdf")
            if fm.fileExists(atPath: final) { continue }
            do {
                try fm.moveItem(atPath: tmp, toPath: final)     // fails rather than replace an existing file
                return final
            } catch {
                if fm.fileExists(atPath: final) { continue }
                return nil
            }
        }
        return nil
    }

    // MARK: - Reading the media

    /// Fills in technicals for up to `maxAnalyzed` clips, with thumbnails for up to `maxThumbs` of them
    /// spread evenly across the card. Four at a time; each one has a time limit.
    static func analyzeAll(_ clips: [Clip], root: String, keepGoing: @escaping () -> Bool) -> [Clip] {
        guard !clips.isEmpty, !root.isEmpty else { return clips }
        let look = LookSetting.contactSheet
        let count = min(clips.count, maxAnalyzed)
        let pictured = (0..<count).filter { clips[$0].kind != .audio && !opaqueExts.contains(clips[$0].container.lowercased()) }
        var wantThumb = Set<Int>()
        if pictured.count <= maxThumbs {
            wantThumb = Set(pictured)
        } else {
            for k in 0..<maxThumbs { wantThumb.insert(pictured[k * pictured.count / maxThumbs]) }
        }

        let out = Shared(clips)
        let lock = NSLock()
        let started = Date()
        let timeouts = Shared(0)
        let workers = 4
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            var i = w
            while i < count {
                if !keepGoing() { return }
                if Date().timeIntervalSince(started) > totalSeconds || timeouts.value >= 6 { return }
                let c = clips[i]
                let path = TransferEngine.join(root, c.rel)
                let thumb = wantThumb.contains(i)
                let done: Clip
                if let got = OffloadReport.withTimeout(OffloadReport.perFileSeconds, { OffloadReport.analyze(c, path: path, thumbnail: thumb, look: look) }) {
                    done = got
                } else {
                    var slow = c
                    slow.analyzed = true
                    slow.note = "Took too long to read"
                    done = slow
                    lock.lock(); timeouts.value += 1; lock.unlock()
                }
                lock.lock()
                var list = out.value
                list[i] = done
                out.value = list
                lock.unlock()
                i += workers
            }
        }
        return out.value
    }

    /// Runs `work` on another thread and gives up waiting after `seconds` (the work is left to finish alone).
    static func withTimeout<T>(_ seconds: Double, _ work: @escaping () -> T) -> T? {
        let box = Shared<T?>(nil)
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            box.value = work()
            sem.signal()
        }
        return sem.wait(timeout: .now() + seconds) == .success ? box.value : nil
    }

    /// `look` is the contact-sheet look for video thumbnails (nil: the saved setting).
    static func analyze(_ clip: Clip, path: String, thumbnail: Bool, look: LookSetting? = nil) -> Clip {
        var c = clip
        c.analyzed = true
        let ext = c.container.lowercased()
        let url = URL(fileURLWithPath: path)
        switch c.kind {
        case .still:
            readStill(&c, url: url, thumbnail: thumbnail)
        case .video, .audio:
            if opaqueExts.contains(ext) {
                c.readable = false
                c.note = "Camera raw; not readable by macOS"
                c.colorInfo.raw = ColorInfo.rawLabel(ext: ext)
            } else {
                readMovie(&c, url: url, thumbnail: thumbnail)
            }
            if c.kind == .video { readSonyXML(&c, path: path) }
            if c.kind == .video { c.color = c.colorInfo.label }
            // The look needs the full colour (the Sony sidecar can change it), so it goes on last.
            if let img = c.thumb {
                if c.kind == .video {
                    let shown = LookTransform.thumbnail(img, info: c.colorInfo, setting: look ?? LookSetting.contactSheet)
                    c.thumb = compact(shown.image)
                    c.look = shown.outcome
                } else {
                    c.thumb = compact(img)
                }
            }
        }
        attachCameraInfo(&c, path: path)
        return c
    }

    private static func formatDescription(_ track: AVAssetTrack) -> CMFormatDescription? {
        (track.formatDescriptions.first as CFTypeRef?).map { $0 as! CMFormatDescription }
    }

    static func fourCC(_ code: FourCharCode) -> String {
        let bytes = [UInt8((code >> 24) & 0xff), UInt8((code >> 16) & 0xff), UInt8((code >> 8) & 0xff), UInt8(code & 0xff)]
        return String(bytes: bytes, encoding: .macOSRoman) ?? "?"
    }

    static func codecName(_ fourCC: String) -> String {
        switch fourCC {
        case "apch": return "ProRes 422 HQ"
        case "apcn": return "ProRes 422"
        case "apcs": return "ProRes 422 LT"
        case "apco": return "ProRes 422 Proxy"
        case "ap4h": return "ProRes 4444"
        case "ap4x": return "ProRes 4444 XQ"
        case "aprn": return "ProRes RAW"
        case "aprh": return "ProRes RAW HQ"
        case "avc1", "avc3": return "H.264"
        case "hvc1", "hev1": return "HEVC"
        case "dvh1", "dvhe": return "HEVC Dolby Vision"
        case "AVdn": return "DNxHD"
        case "AVdh": return "DNxHR"
        case "jpeg", "mjpa", "mjpb", "mjpg": return "Motion JPEG"
        case "mp4v": return "MPEG-4"
        case "xdvc", "xd5a", "xd5b", "xd5c", "xd5d", "xd5e", "xd5f", "xdhd", "xdh2": return "XDCAM"
        case "av01": return "AV1"
        case "vp09": return "VP9"
        case "BRAW", "braw": return "Blackmagic RAW"
        default: return fourCC.trimmingCharacters(in: .whitespaces)
        }
    }

    private static func readMovie(_ c: inout Clip, url: URL, thumbnail: Bool) {
        let asset = AVURLAsset(url: url)
        let videoTracks = asset.tracks(withMediaType: .video)
        let audioTracks = asset.tracks(withMediaType: .audio)
        if videoTracks.isEmpty && audioTracks.isEmpty {
            c.readable = false
            c.note = "Not readable by macOS"
            return
        }
        var seconds = asset.duration.seconds
        if let v = videoTracks.first {
            let shown = v.naturalSize.applying(v.preferredTransform)
            c.width = Int(abs(shown.width).rounded())
            c.height = Int(abs(shown.height).rounded())
            let fps = Double(v.nominalFrameRate)
            if fps.isFinite && fps > 0 { c.fps = fps }
            if let fd = formatDescription(v) {
                let code = fourCC(CMFormatDescriptionGetMediaSubType(fd))
                c.codec = codecName(code)
                var info = colorInfo(fd, code: code)
                var parsedBits: Int?
                if let d = sampleAtom(fd, "hvcC"), let p = ColorInfo.hvcC([UInt8](d)) {
                    info.chroma = ColorInfo.chromaName(p.chroma)
                    parsedBits = p.bits
                } else if let d = sampleAtom(fd, "avcC"), let p = ColorInfo.avcC([UInt8](d)) {
                    info.chroma = ColorInfo.chromaName(p.chroma)
                    parsedBits = p.bits
                }
                c.bits = bitDepth(fd, code: code, parsed: parsedBits)
                // A camera that names its gamma or gamut in the movie's metadata knows better than the stream tags.
                let meta = ColorInfo.fromMetadata(metadataPairs(asset))
                if let t = meta.transfer { info.transfer = t }
                if let g = meta.gamut { info.gamut = g }
                if info.raw != nil { info = ColorInfo(raw: info.raw) }   // raw has no picture colour yet
                c.colorInfo = info
            }
            if !(seconds.isFinite && seconds > 0) { seconds = v.timeRange.duration.seconds }
        } else if c.kind == .video {
            c.kind = .audio
        }
        if seconds.isFinite && seconds > 0 {
            c.duration = seconds
            c.dataRate = Double(c.size) * 8 / seconds
        }
        for t in audioTracks {
            guard let fd = formatDescription(t),
                  let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee else { continue }
            c.channels += Int(asbd.mChannelsPerFrame)
            if asbd.mSampleRate > 0 { c.sampleRate = asbd.mSampleRate }
            if asbd.mBitsPerChannel > 0 { c.audioBits = Int(asbd.mBitsPerChannel) }
        }
        if c.kind == .audio && c.codec == nil, let t = audioTracks.first, let fd = formatDescription(t) {
            let code = fourCC(CMFormatDescriptionGetMediaSubType(fd))
            c.codec = code == "lpcm" || code == "sowt" || code == "twos" || code == "in24" || code == "in32" ? "PCM"
                : (code == "aac " ? "AAC" : code.trimmingCharacters(in: .whitespaces))
        }
        c.timecode = startTimecode(asset)
        if thumbnail && !videoTracks.isEmpty {
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 320, height: 320)
            let tolerance = CMTime(seconds: 2, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tolerance
            gen.requestedTimeToleranceAfter = tolerance
            let at = CMTime(seconds: max(0, (c.duration ?? 0) * 0.1), preferredTimescale: 600)
            if let img = try? gen.copyCGImage(at: at, actualTime: nil) { c.thumb = img }   // compacted in analyze, after the look
        }
    }

    private static func bitDepth(_ fd: CMFormatDescription, code: String, parsed: Int?) -> Int? {
        if let b = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int, b > 0 {
            return b
        }
        if let parsed { return parsed }
        switch code {
        case "apch", "apcn", "apcs", "apco": return 10
        case "ap4h", "ap4x": return 12
        case "avc1", "avc3": return 8
        default: return nil
        }
    }

    /// Colour tags from the stream's format description (primaries, transfer, matrix, range).
    private static func colorInfo(_ fd: CMFormatDescription, code: String) -> ColorInfo {
        func ext(_ key: CFString) -> CFPropertyList? { CMFormatDescriptionGetExtension(fd, extensionKey: key) }
        let gamma = (ext(kCMFormatDescriptionExtension_GammaLevel) as? NSNumber)?.doubleValue
        let full = (ext(kCMFormatDescriptionExtension_FullRangeVideo) as? NSNumber)?.boolValue
        var info = ColorInfo.describe(primaries: ext(kCMFormatDescriptionExtension_ColorPrimaries) as? String,
                                      transfer: ext(kCMFormatDescriptionExtension_TransferFunction) as? String,
                                      matrix: ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String,
                                      gammaLevel: gamma, fullRange: full)
        info.chroma = ColorInfo.chroma(fourCC: code)
        info.raw = ColorInfo.rawLabel(fourCC: code)
        return info
    }

    /// One of the codec configuration boxes ("avcC", "hvcC") the sample description carries.
    private static func sampleAtom(_ fd: CMFormatDescription, _ name: String) -> Data? {
        guard let atoms = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
                as? [String: Any] else { return nil }
        if let d = atoms[name] as? Data { return d }
        if let list = atoms[name] as? [Data] { return list.first }
        return nil
    }

    /// Short text metadata in the movie (QuickTime keys, user data), as key and value.
    private static func metadataPairs(_ asset: AVAsset) -> [(key: String, value: String)] {
        var out: [(key: String, value: String)] = []
        for format in asset.availableMetadataFormats {
            for item in asset.metadata(forFormat: format) {
                guard let value = item.stringValue, !value.isEmpty, value.count <= 120 else { continue }
                let key = item.identifier?.rawValue ?? item.key.map { "\($0)" } ?? ""
                if !key.isEmpty { out.append((key: key, value: value)) }
                if out.count > 200 { return out }
            }
        }
        return out
    }

    /// Self-test hook: the start timecode of a movie file.
    static func startTimecodeForTest(_ path: String) -> String? {
        startTimecode(AVURLAsset(url: URL(fileURLWithPath: path)))
    }

    /// The first frame number in the timecode track, as HH:MM:SS:FF (";" before the frames for drop frame).
    private static func startTimecode(_ asset: AVURLAsset) -> String? {
        guard let t = TimecodeRead.start(asset) else { return nil }
        return timecode(frame: t.frame, quanta: t.quanta, dropFrame: t.dropFrame)
    }

    static func timecode(frame: Int64, quanta: Int, dropFrame: Bool) -> String {
        var f = frame
        let q = Int64(quanta)
        let drop = dropFrame && (quanta == 30 || quanta == 60)
        if drop {
            let d: Int64 = quanta == 30 ? 2 : 4
            let per10 = q * 600 - d * 9
            let perMin = q * 60 - d
            let tens = f / per10
            let rest = f % per10
            f += d * 9 * tens
            if rest > d { f += d * ((rest - d) / perMin) }
        }
        let ff = f % q
        let ss = (f / q) % 60
        let mm = (f / (q * 60)) % 60
        let hh = (f / (q * 3600)) % 24
        return String(format: "%02lld:%02lld:%02lld", hh, mm, ss) + (drop ? ";" : ":") + String(format: "%02lld", ff)
    }

    /// Sony cameras keep timecode, camera model and picture profile in "<clip>M01.XML" beside the clip.
    private static func readSonyXML(_ c: inout Clip, path: String) {
        let stem = (path as NSString).deletingPathExtension
        var text: String?
        for candidate in [stem + "M01.XML", stem + "M01.xml"] {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: candidate),
               let size = (attrs[.size] as? NSNumber)?.intValue, size < 512_000,
               let s = try? String(contentsOfFile: candidate, encoding: .utf8) {
                text = s
                break
            }
        }
        guard let xml = text else { return }
        if c.camera == nil, let model = firstMatch(#"<Device[^>]*modelName="([^"]+)""#, in: xml) { c.camera = model }
        // The camera's own record of gamma and gamut beats the stream tags (Sony tags S-Log3 clips as Rec.709).
        let sony = ColorInfo.sony(xml)
        if let t = sony.transfer { c.colorInfo.transfer = t }
        if let g = sony.gamut { c.colorInfo.gamut = g }
        if let p = sony.primaries { c.colorInfo.primaries = p }
        if let m = sony.matrix { c.colorInfo.matrix = m }
        // value="FFSSMMHH": frames, seconds, minutes, hours, two digits each.
        if c.timecode == nil, let v = firstMatch(#"<LtcChange[^>]*frameCount="0"[^>]*value="([0-9A-Fa-f]{8})""#, in: xml) {
            let digits = Array(v)
            func pair(_ k: Int) -> Int? { Int(String(digits[k * 2...k * 2 + 1])) }
            if let fr = Int(String(digits[0...1]), radix: 16), let s = pair(1), let m = pair(2), let h = pair(3) {
                let dropBit = fr & 0x40 != 0
                let frames = ((fr & 0x30) >> 4) * 10 + (fr & 0x0f)     // BCD, without the drop-frame bit
                c.timecode = String(format: "%02d:%02d:%02d", h, m, s) + (dropBit ? ";" : ":") + String(format: "%02d", frames)
            }
        }
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []),
              let m = re.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    private static func readStill(_ c: inout Clip, url: URL, thumbnail: Bool) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(src) > 0 else {
            c.readable = false
            c.note = "Not readable by macOS"
            return
        }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let turned = orientation >= 5 && orientation <= 8
        c.width = turned ? h : w
        c.height = turned ? w : h
        if let depth = (props[kCGImagePropertyDepth] as? NSNumber)?.intValue, depth > 0 { c.bits = depth }
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let make = (tiff[kCGImagePropertyTIFFMake] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let model = (tiff[kCGImagePropertyTIFFModel] as? String ?? "").trimmingCharacters(in: .whitespaces)
            if !model.isEmpty {
                let first = make.split(separator: " ").first.map(String.init) ?? ""
                c.camera = first.isEmpty || model.lowercased().hasPrefix(first.lowercased()) ? model : "\(first) \(model)"
            }
        }
        c.codec = c.container == "JPG" ? "JPEG" : c.container
        if thumbnail {
            let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 320]
            if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) { c.thumb = compact(img) }
        }
    }

    /// Re-encodes a thumbnail as JPEG so the PDF stores it compressed (a contact sheet stays a few hundred KB).
    private static func compact(_ image: CGImage) -> CGImage {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.jpeg" as CFString, 1, nil) else { return image }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(dest), let provider = CGDataProvider(data: data as CFData),
              let jpeg = CGImage(jpegDataProviderSource: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return image }
        return jpeg
    }
}

// MARK: - Colour

extension OffloadReport {
    /// What a clip says about its picture: primaries, transfer (gamma or log curve), matrix, range, chroma,
    /// the camera's gamut and whether it is camera raw. Only what the file or the camera's sidecar states;
    /// nothing is guessed from names or looks. Pure string and number logic, so the self-test can call it.
    struct ColorInfo: Equatable {
        var primaries: String?      // Rec.709, Rec.2020, P3, DCI-P3, Rec.601
        var transfer: String?       // Rec.709, sRGB, HLG, PQ, Linear, Gamma 2.2, or a camera log (S-Log3…)
        var matrix: String?         // YCbCr matrix: Rec.709, Rec.601, Rec.2020
        var gamut: String?          // camera gamut, e.g. S-Gamut3.Cine
        var fullRange: Bool?
        var chroma: String?         // 4:2:0, 4:2:2, 4:4:4
        var raw: String?            // BRAW, R3D, ARRIRAW, ProRes RAW…

        static let logCurves: Set<String> = ["S-Log", "S-Log2", "S-Log3", "Apple Log", "C-Log", "C-Log2", "C-Log3", "V-Log",
                                             "N-Log", "F-Log", "F-Log2", "LogC3", "LogC4", "D-Log", "D-Log M",
                                             "BMD Film", "BMD Film Gen5", "RED Log3G10"]

        var isLog: Bool { transfer.map { Self.logCurves.contains($0) } ?? false }
        var isHDR: Bool { transfer == "HLG" || transfer == "PQ" }
        var isEmpty: Bool { self == ColorInfo() }

        /// Compact label: "S-Log3 / S-Gamut3.Cine", "HLG / Rec.2020", "Rec.709". Nil for raw or when nothing is known.
        var label: String? {
            if raw != nil { return nil }
            let p = gamut ?? primaries
            guard let t = transfer else { return p }
            guard let p else { return t }
            if t == p || (t == "sRGB" && p == "Rec.709") { return t }
            return "\(t) / \(p)"
        }

        /// The matrix, only when it isn't the usual one for the primaries ("Rec.601 matrix").
        var matrixNote: String? {
            guard let m = matrix, gamut == nil, let p = primaries else { return nil }
            let usual: String
            switch p {
            case "Rec.2020": usual = "Rec.2020"
            case "Rec.601": usual = "Rec.601"
            default: usual = "Rec.709"
            }
            return m == usual ? nil : "\(m) matrix"
        }

        /// Lowercase letters and digits only: "S-Gamut3.Cine" and "s-gamut3-cine" both become "sgamut3cine".
        static func squash(_ s: String) -> String {
            var out = ""
            for u in s.lowercased().unicodeScalars where u.isASCII && CharacterSet.alphanumerics.contains(u) {
                out.unicodeScalars.append(u)
            }
            return out
        }

        /// Builds the colour from CoreMedia's format description values (kCMFormatDescriptionColorPrimaries_…).
        static func describe(primaries: String?, transfer: String?, matrix: String?,
                             gammaLevel: Double? = nil, fullRange: Bool? = nil) -> ColorInfo {
            var c = ColorInfo()
            c.primaries = primaries.flatMap(primariesName)
            c.transfer = transfer.flatMap { transferName($0, gammaLevel: gammaLevel) }
            c.matrix = matrix.flatMap(matrixName)
            c.fullRange = fullRange
            return c
        }

        static func primariesName(_ s: String) -> String? {
            let k = squash(s)
            if k.contains("709") { return "Rec.709" }
            if k.contains("2020") || k.contains("2100") { return "Rec.2020" }
            if k.contains("dcip3") { return "DCI-P3" }
            if k.contains("p3") { return "P3" }
            if k.contains("601") || k.contains("ebu3213") || k == "smptec" || k.contains("170m") { return "Rec.601" }
            return nil
        }

        static func matrixName(_ s: String) -> String? {
            let k = squash(s)
            if k.contains("709") { return "Rec.709" }
            if k.contains("601") { return "Rec.601" }
            if k.contains("2020") { return "Rec.2020" }
            if k.contains("240m") { return "SMPTE 240M" }
            return nil
        }

        /// A gamma or transfer name: a camera log curve first, then the standard curves.
        static func transferName(_ s: String, gammaLevel: Double? = nil) -> String? {
            if let log = logName(s) { return log }
            let k = squash(s)
            if k.contains("hlg") { return "HLG" }
            if k.contains("2084") || k == "pq" || k.hasSuffix("pq") { return "PQ" }
            if k.contains("srgb") { return "sRGB" }
            if k.contains("linear") { return "Linear" }
            if k.contains("709") { return "Rec.709" }
            if k.contains("2020") { return "Rec.2020" }
            if k.contains("240m") { return "SMPTE 240M" }
            if k.contains("428") { return "DCI (ST 428)" }
            if k == "usegamma", let g = gammaLevel, g > 0 { return String(format: "Gamma %.1f", g) }
            if k.contains("scinetone") { return "S-Cinetone" }
            return nil
        }

        /// Camera log curves (and two in-camera looks) by the names cameras write. Order matters:
        /// "canonlog" before "nlog", "slog3" before "slog".
        static func logName(_ s: String) -> String? {
            let k = squash(s)
            let table: [(String, String)] = [
                ("canonlog3", "C-Log3"), ("canonlog2", "C-Log2"), ("canonlog", "C-Log"),
                ("clog3", "C-Log3"), ("clog2", "C-Log2"), ("clog", "C-Log"),
                ("applelog", "Apple Log"),
                ("slog3", "S-Log3"), ("slog2", "S-Log2"), ("slog", "S-Log"),
                ("vlog", "V-Log"),
                ("flog2", "F-Log2"), ("flog", "F-Log"),
                ("logc4", "LogC4"), ("logc3", "LogC3"),
                ("dlogm", "D-Log M"), ("dlog", "D-Log"),
                ("nlog", "N-Log"),
                ("log3g10", "RED Log3G10"),
                ("filmgen5", "BMD Film Gen5"), ("blackmagicdesignfilm", "BMD Film"), ("bmdfilm", "BMD Film"),
            ]
            for (needle, name) in table where k.contains(needle) { return name }
            if k.contains("logc") && !k.contains("logcurve") { return "LogC3" }
            if k == "flat" || k == "protuneflat" { return "Flat" }
            return nil
        }

        /// Camera gamut names; falls back to the standard primaries ("rec709" → Rec.709).
        static func gamutName(_ s: String) -> String? {
            let k = squash(s)
            let table: [(String, String)] = [
                ("sgamut3cine", "S-Gamut3.Cine"), ("sgamut3", "S-Gamut3"), ("sgamut", "S-Gamut"),
                ("vgamut", "V-Gamut"), ("cinemagamut", "Cinema Gamut"),
                ("blackmagicwidegamut", "Blackmagic Wide Gamut"), ("bmdwidegamut", "Blackmagic Wide Gamut"),
                ("redwidegamutrgb", "REDWideGamutRGB"), ("redwidegamut", "REDWideGamutRGB"),
                ("widegamut4", "ARRI Wide Gamut 4"), ("awg4", "ARRI Wide Gamut 4"),
                ("widegamut3", "ARRI Wide Gamut 3"), ("awg3", "ARRI Wide Gamut 3"), ("alexawidegamut", "ARRI Wide Gamut 3"),
                ("dgamut", "D-Gamut"), ("fgamut", "F-Gamut"),
            ]
            for (needle, name) in table where k.contains(needle) { return name }
            if k == "awg" { return "ARRI Wide Gamut 3" }
            if k == "rwg" { return "REDWideGamutRGB" }
            return primariesName(s)
        }

        static var standardPrimaries: Set<String> { ["Rec.709", "Rec.2020", "P3", "DCI-P3", "Rec.601"] }

        /// Gamma, gamut and matrix from a Sony "<clip>M01.XML" (CaptureGammaEquation, CaptureColorPrimaries,
        /// CodingEquations). A standard gamut lands in `primaries`, a camera gamut in `gamut`.
        static func sony(_ xml: String) -> ColorInfo {
            func item(_ name: String) -> String? {
                OffloadReport.firstMatch(#"<Item\s[^>]*name=""# + name + #""[^>]*\svalue="([^"]+)""#, in: xml)
                    ?? OffloadReport.firstMatch(#"<Item\s[^>]*value="([^"]+)"[^>]*\sname=""# + name + "\"", in: xml)
            }
            var c = ColorInfo()
            if let g = item("CaptureGammaEquation") { c.transfer = transferName(g) }
            if let p = item("CaptureColorPrimaries"), let name = gamutName(p) {
                if standardPrimaries.contains(name) { c.primaries = name } else { c.gamut = name }
            }
            if let m = item("CodingEquations") { c.matrix = matrixName(m) }
            return c
        }

        /// Gamma and gamut from movie metadata whose key names them (e.g. a "…gamma" key holding "V-Log").
        /// Values that aren't a known name are ignored.
        static func fromMetadata(_ pairs: [(key: String, value: String)]) -> (transfer: String?, gamut: String?) {
            var transfer: String?
            var gamut: String?
            for (key, value) in pairs {
                let k = squash(key)
                if transfer == nil, k.contains("gamma") || k.contains("transferfunction") || k.contains("transfercharacteristic") || k.contains("logcurve") {
                    transfer = transferName(value)
                }
                if gamut == nil, k.contains("gamut") || k.contains("colorprimaries") || k.contains("colourprimaries") {
                    gamut = gamutName(value)
                }
            }
            return (transfer, gamut)
        }

        /// Camera raw by file extension: formats macOS can't open.
        static func rawLabel(ext: String) -> String? {
            switch ext.lowercased() {
            case "braw": return "BRAW"
            case "r3d": return "R3D"
            case "ari", "arx": return "ARRIRAW"
            case "crm": return "Cinema RAW Light"
            case "nev": return "N-RAW"
            default: return nil
            }
        }

        /// Camera raw inside a movie AVFoundation can open (ProRes RAW).
        static func rawLabel(fourCC: String) -> String? {
            fourCC == "aprn" || fourCC == "aprh" ? "ProRes RAW" : nil
        }

        /// Chroma subsampling the codec implies on its own (ProRes, XDCAM HD422).
        static func chroma(fourCC: String) -> String? {
            switch fourCC {
            case "apch", "apcn", "apcs", "apco": return "4:2:2"
            case "ap4h", "ap4x": return "4:4:4"
            case "xd5a", "xd5b", "xd5c", "xd5d", "xd5e", "xd5f": return "4:2:2"
            default: return nil
            }
        }

        static func chromaName(_ idc: Int) -> String? {
            switch idc {
            case 0: return "4:0:0"
            case 1: return "4:2:0"
            case 2: return "4:2:2"
            case 3: return "4:4:4"
            default: return nil
            }
        }

        /// chroma_format_idc and luma bit depth from an HEVC configuration box (ISO/IEC 14496-15).
        static func hvcC(_ d: [UInt8]) -> (chroma: Int, bits: Int)? {
            guard d.count >= 23, d[0] == 1 else { return nil }
            return (Int(d[16] & 0x03), Int(d[17] & 0x07) + 8)
        }

        /// The same from an AVC configuration box. High 10/4:2:2/4:4:4 profiles carry it after the parameter
        /// sets; Baseline, Main and Extended are always 8-bit 4:2:0.
        static func avcC(_ d: [UInt8]) -> (chroma: Int, bits: Int)? {
            guard d.count >= 7, d[0] == 1 else { return nil }
            let profile = Int(d[1])
            guard [66, 77, 88, 100, 110, 122, 244].contains(profile) else { return nil }
            if profile == 66 || profile == 77 || profile == 88 { return (1, 8) }
            var i = 5
            let sps = Int(d[i] & 0x1f)
            i += 1
            for _ in 0..<sps {
                guard i + 2 <= d.count else { return nil }
                i += 2 + (Int(d[i]) << 8 | Int(d[i + 1]))
            }
            guard i < d.count else { return nil }
            let pps = Int(d[i])
            i += 1
            for _ in 0..<pps {
                guard i + 2 <= d.count else { return nil }
                i += 2 + (Int(d[i]) << 8 | Int(d[i + 1]))
            }
            guard i + 2 <= d.count else { return nil }      // some writers leave the extension out
            return (Int(d[i] & 0x03), Int(d[i + 1] & 0x07) + 8)
        }
    }
}
