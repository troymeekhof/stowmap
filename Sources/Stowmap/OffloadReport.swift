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
        var color: String?
        var camera: String?
        var thumb: CGImage?

        var name: String { (rel as NSString).lastPathComponent }
    }

    static let videoExts: Set<String> = ["mov", "mp4", "m4v", "mxf", "avi", "mts", "m2ts", "mkv", "3gp", "insv",
                                         "mpg", "mpeg", "braw", "r3d", "crm", "nev", "ari"]
    /// Camera raw video that macOS has no reader for; listed without opening it.
    static let opaqueExts: Set<String> = ["braw", "r3d", "crm", "nev", "ari"]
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
                if let got = OffloadReport.withTimeout(OffloadReport.perFileSeconds, { OffloadReport.analyze(c, path: path, thumbnail: thumb) }) {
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

    static func analyze(_ clip: Clip, path: String, thumbnail: Bool) -> Clip {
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
            } else {
                readMovie(&c, url: url, thumbnail: thumbnail)
            }
            if c.kind == .video { readSonyXML(&c, path: path) }
        }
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
                c.bits = bitDepth(fd, code: code)
                c.color = colorName(fd)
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
            if let img = try? gen.copyCGImage(at: at, actualTime: nil) { c.thumb = compact(img) }
        }
    }

    private static func bitDepth(_ fd: CMFormatDescription, code: String) -> Int? {
        if let b = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int, b > 0 {
            return b
        }
        switch code {
        case "apch", "apcn", "apcs", "apco": return 10
        case "ap4h", "ap4x": return 12
        case "avc1", "avc3": return 8
        default: return nil
        }
    }

    private static func colorName(_ fd: CMFormatDescription) -> String? {
        let transfer = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? ""
        let primaries = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String ?? ""
        if transfer.contains("HLG") { return "HLG" }
        if transfer.contains("2084") || transfer.contains("PQ") { return "PQ" }
        if transfer.lowercased().contains("log") { return transfer.contains("Apple") ? "Apple Log" : "Log" }
        if primaries.contains("2020") { return "Rec.2020" }
        if primaries.contains("P3") { return "P3" }
        if transfer.contains("709") || primaries.contains("709") { return "Rec.709" }
        return nil
    }

    /// Self-test hook: the start timecode of a movie file.
    static func startTimecodeForTest(_ path: String) -> String? {
        startTimecode(AVURLAsset(url: URL(fileURLWithPath: path)))
    }

    /// The first frame number in the timecode track, as HH:MM:SS:FF (";" before the frames for drop frame).
    private static func startTimecode(_ asset: AVURLAsset) -> String? {
        guard let track = asset.tracks(withMediaType: .timecode).first, let fd = formatDescription(track) else { return nil }
        let type = fourCC(CMFormatDescriptionGetMediaSubType(fd))
        guard type == "tmcd" || type == "tc64" else { return nil }
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        defer { reader.cancelReading() }
        guard let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        var frame: Int64 = 0
        if type == "tc64" {
            var raw: Int64 = 0
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 8, destination: &raw) == 0 else { return nil }
            frame = Int64(bigEndian: raw)
        } else {
            var raw: Int32 = 0
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &raw) == 0 else { return nil }
            frame = Int64(Int32(bigEndian: raw))
        }
        let quanta = Int(CMTimeCodeFormatDescriptionGetFrameQuanta(fd))
        let flags = CMTimeCodeFormatDescriptionGetTimeCodeFlags(fd)
        guard quanta > 0, frame >= 0 else { return nil }
        return timecode(frame: frame, quanta: quanta, dropFrame: flags & 1 != 0)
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
        if let gamma = firstMatch(#"name="CaptureGammaEquation"\s+value="([^"]+)""#, in: xml) {
            let g = gamma.lowercased()
            if g.contains("s-log3") || g.contains("slog3") { c.color = "S-Log3" }
            else if g.contains("s-log2") || g.contains("slog2") { c.color = "S-Log2" }
            else if g.contains("hlg") { c.color = "HLG" }
            else if g.contains("cinetone") { c.color = "S-Cinetone" }
            else if g.contains("709") { c.color = "Rec.709" }
        }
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

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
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
