import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage
import CoreText
import CoreGraphics

// Dailies: review copies with the look baked in and burn-ins, for a client or a director to watch on anything.
//
//     <output>/<clip name>.mp4        H.264, at most 1920 wide (never enlarged, even sizes), AAC stereo
//
//  - The picture goes through the same look as the report contact sheets (LookTransform.swift): Rec.709, as
//    shot, or the user's .cube. Then the burn-ins: clip name top left, running source timecode bottom right
//    (start timecode + frame count), optional text top right ("For review") and an optional date bottom left.
//  - Sound: the first audio track mixed down to stereo, AAC 160 kb/s. Frame rate and length are kept.
//  - Camera raw is skipped with a note, as for proxies. Originals are only read.
//  - Written under a hidden temporary name and renamed when complete; never overwrites ("C0001 2.mp4");
//    the temporary file is removed on failure or stop.
//  - Cloud folders (Google Drive, Dropbox, OneDrive, iCloud Drive) are just folders here: the provider's own
//    app uploads what lands in them. No network calls.

struct DailiesSettings: Sendable, Codable, Equatable {
    var enabled = false                 // after every copy started from the form
    var look = LookSetting()
    var base = ""                       // "" = ~/Movies/Stowmap Dailies
    var datedFolder = true              // a yyyy-MM-dd folder inside `base`
    var burnName = true
    var burnTimecode = true
    var text = ""                       // top right, e.g. "For review"
    var burnDate = false
    var folder = ""                     // the resolved output folder of one queued job (set when it's queued)

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? false
        look = (try? c.decodeIfPresent(LookSetting.self, forKey: .look)) ?? LookSetting()
        base = (try? c.decodeIfPresent(String.self, forKey: .base)) ?? ""
        datedFolder = (try? c.decodeIfPresent(Bool.self, forKey: .datedFolder)) ?? true
        burnName = (try? c.decodeIfPresent(Bool.self, forKey: .burnName)) ?? true
        burnTimecode = (try? c.decodeIfPresent(Bool.self, forKey: .burnTimecode)) ?? true
        text = (try? c.decodeIfPresent(String.self, forKey: .text)) ?? ""
        burnDate = (try? c.decodeIfPresent(Bool.self, forKey: .burnDate)) ?? false
        folder = ""
    }

    static var defaultBase: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Movies/Stowmap Dailies")
    }

    static func dayName(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    var basePath: String { base.isEmpty ? Self.defaultBase : base }

    /// Where a job started now writes its files.
    func outputFolder(_ date: Date = Date()) -> String {
        datedFolder ? (basePath as NSString).appendingPathComponent(Self.dayName(date)) : basePath
    }

    private static let defaultsKey = "dailiesSettings"

    static func saved() -> DailiesSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(DailiesSettings.self, from: data) else { return DailiesSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
    }

    var lookTitle: String {
        switch look.choice {
        case .rec709: return "Rec.709 look"
        case .asShot: return "as shot"
        case .lut: return look.lutName ?? "your LUT"
        }
    }

    var summary: String {
        var parts = ["H.264", lookTitle]
        if burnName || burnTimecode || !text.isEmpty || burnDate { parts.append("burn-ins") }
        return parts.joined(separator: ", ")
    }
}

struct DailyResult: Identifiable, Sendable {
    enum Outcome: Sendable { case made, native, unreadable, failed, stopped }
    let id = UUID()
    let clip: String
    let outcome: Outcome
    let note: String
    var output: String?
    var name: String { (clip as NSString).lastPathComponent }
}

/// Makes dailies one clip at a time. `run` blocks; call it off the main thread.
final class DailiesMaker: @unchecked Sendable {
    typealias Progress = ProxyMaker.Progress

    static let maxWidth = 1920

    let settings: DailiesSettings
    let folder: String
    private let lock = NSLock()
    private var cancelled = false
    private var state = Progress()
    private var done: [DailyResult] = []
    private let made = Date()

    init(settings: DailiesSettings, folder: String) {
        self.settings = settings
        self.folder = folder
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var progress: Progress { lock.lock(); defer { lock.unlock() }; return state }
    var results: [DailyResult] { lock.lock(); defer { lock.unlock() }; return done }

    private func update(_ change: (inout Progress) -> Void) {
        lock.lock(); change(&state); lock.unlock()
    }

    /// Video clips under the roots, leaving out anything already inside the output folder.
    static func clips(under roots: [String], folder: String, keepGoing: () -> Bool) -> [String] {
        let out = (folder as NSString).standardizingPath
        return ProxyMaker.clips(under: roots, keepGoing: keepGoing)
            .filter { !(($0 as NSString).standardizingPath + "/").hasPrefix(out + "/") }
    }

    /// At most 1920 wide, the shape kept, even numbers, never enlarged.
    static func outputSize(width: Int, height: Int) -> (width: Int, height: Int) {
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        let w = Double(width), h = Double(height)
        guard width > maxWidth else { return (even(w), even(h)) }
        return (even(Double(maxWidth)), even(h * Double(maxWidth) / w))
    }

    /// "<folder>/C0001.mp4", or "C0001 2.mp4" (and up) when that name is taken.
    static func freeName(for clip: String, in folder: String) -> String {
        let base = ((clip as NSString).lastPathComponent as NSString).deletingPathExtension
        let fm = FileManager.default
        var n = 1
        while true {
            let name = n == 1 ? base + ".mp4" : "\(base) \(n).mp4"
            let path = (folder as NSString).appendingPathComponent(name)
            if !fm.fileExists(atPath: path) && !fm.fileExists(atPath: tempPath(for: path)) { return path }
            n += 1
        }
    }

    /// Hidden, beside the final file, so a cloud app is less likely to pick it up half written.
    static func tempPath(for final: String) -> String {
        let dir = (final as NSString).deletingLastPathComponent
        return (dir as NSString).appendingPathComponent("." + (final as NSString).lastPathComponent + ProxyMaker.partialSuffix)
    }

    /// The picture's orientation from a track's preferred transform (phone clips are often stored sideways).
    static func orientation(_ t: CGAffineTransform) -> CGImagePropertyOrientation {
        let angle = atan2(Double(t.b), Double(t.a)) * 180 / .pi
        if abs(angle - 90) < 1 { return .right }
        if abs(angle + 90) < 1 { return .left }
        if abs(abs(angle) - 180) < 1 { return .down }
        return .up
    }

    // MARK: run

    func run(_ clips: [String]) -> [DailyResult] {
        update { $0.listing = false; $0.clipCount = clips.count; $0.overall = 0 }
        let fm = FileManager.default
        let folderExisted = fm.fileExists(atPath: folder)
        var weights: [Double] = []
        for c in clips {
            if isCancelled { break }
            let ext = (c as NSString).pathExtension.lowercased()
            if ProxyMaker.rawExtensions.contains(ext) || ext == "dng" { weights.append(0.05); continue }
            let d = AVURLAsset(url: URL(fileURLWithPath: c)).duration.seconds
            weights.append(d.isFinite && d > 0 ? d : 1)
        }
        let total = max(0.0001, weights.reduce(0, +))
        // Several clips at once, like proxies: decode, look, burn-ins and H.264 encode each have their own
        // hardware, and one clip alone leaves most of it idle.
        let lanes = max(1, min(clips.count, ProxyMaker.lanes(for: clips)))
        let tally = NSLock()
        var next = 0
        var finishedWeight = 0.0
        var partial: [Int: Double] = [:]
        func overall() -> Double {
            var sum = finishedWeight
            for (i, f) in partial { sum += (i < weights.count ? weights[i] : 1) * f }
            return min(1, sum / total)
        }
        DispatchQueue.concurrentPerform(iterations: lanes) { _ in
            while true {
                tally.lock()
                if isCancelled || next >= clips.count { tally.unlock(); return }
                let i = next
                next += 1
                partial[i] = 0
                tally.unlock()
                let clip = clips[i]
                let w = i < weights.count ? weights[i] : 1
                update {
                    $0.clipIndex = i
                    $0.clipName = (clip as NSString).lastPathComponent
                    $0.clipFraction = 0
                }
                let r = makeOne(clip) { [weak self] f in
                    tally.lock()
                    partial[i] = min(1, max(0, f))
                    let o = overall()
                    tally.unlock()
                    self?.update {
                        $0.clipFraction = min(1, max(0, f))
                        $0.overall = o
                    }
                }
                lock.lock(); done.append(r); lock.unlock()
                tally.lock()
                partial[i] = nil
                finishedWeight += w
                let o = overall()
                tally.unlock()
                update { $0.overall = o }
                if r.outcome == .stopped { return }
            }
        }
        // Leave no empty folder we made ourselves.
        if !folderExisted, let left = try? fm.contentsOfDirectory(atPath: folder), left.isEmpty {
            try? fm.removeItem(atPath: folder)
        }
        return results
    }

    private enum Attempt {
        case ok(String)
        case failed(String)
        case stopped
    }

    private static let cantRead = "macOS can't read"
    private static let names = NSLock()
    private static var taken = Set<String>()

    private func makeOne(_ clip: String, progress: @escaping (Double) -> Void) -> DailyResult {
        let ext = (clip as NSString).pathExtension.lowercased()
        if ProxyMaker.rawExtensions.contains(ext) || ext == "dng" {
            return DailyResult(clip: clip, outcome: .native, note: "Camera raw; macOS can't decode it, so no daily was made")
        }
        let fm = FileManager.default
        do { try fm.createDirectory(atPath: folder, withIntermediateDirectories: true) } catch {
            return DailyResult(clip: clip, outcome: .failed, note: "Couldn't make the output folder (\(error.localizedDescription))")
        }
        // Two lanes must never pick the same name (clips called the same in different folders).
        Self.names.lock()
        var planned = Self.freeName(for: clip, in: folder)
        var bump = 2
        while Self.taken.contains(planned) {
            let base = ((clip as NSString).lastPathComponent as NSString).deletingPathExtension
            planned = (folder as NSString).appendingPathComponent("\(base) \(bump).mp4")
            bump += 1
        }
        Self.taken.insert(planned)
        Self.names.unlock()
        defer { Self.names.lock(); Self.taken.remove(planned); Self.names.unlock() }
        let temp = Self.tempPath(for: planned)
        try? fm.removeItem(atPath: temp)
        let outcome = encode(clip, to: temp, progress: progress)
        switch outcome {
        case .ok(let note):
            // Someone may have put a file with that name there meanwhile: take the next free one.
            var final = planned
            for _ in 0..<50 {
                do {
                    try fm.moveItem(atPath: temp, toPath: final)
                    return DailyResult(clip: clip, outcome: .made, note: note, output: final)
                } catch {
                    if fm.fileExists(atPath: final) { final = Self.freeName(for: clip, in: folder); continue }
                    try? fm.removeItem(atPath: temp)
                    return DailyResult(clip: clip, outcome: .failed, note: "Couldn't give the daily its name (\(error.localizedDescription))")
                }
            }
            try? fm.removeItem(atPath: temp)
            return DailyResult(clip: clip, outcome: .failed, note: "Couldn't find a free name for the daily")
        case .stopped:
            try? fm.removeItem(atPath: temp)
            return DailyResult(clip: clip, outcome: .stopped, note: "Stopped")
        case .failed(let why):
            try? fm.removeItem(atPath: temp)
            return DailyResult(clip: clip, outcome: why.hasPrefix(Self.cantRead) ? .unreadable : .failed, note: why)
        }
    }

    private final class Pump: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: String?
        var frames = 0
        var lastPTS = CMTime.invalid
        var error: String? {
            get { lock.lock(); defer { lock.unlock() }; return _error }
            set { lock.lock(); if _error == nil { _error = newValue }; lock.unlock() }
        }
    }

    private func encode(_ clip: String, to temp: String, progress: @escaping (Double) -> Void) -> Attempt {
        let url = URL(fileURLWithPath: clip)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let vTrack = asset.tracks(withMediaType: .video).first else {
            return .failed("\(Self.cantRead) the video in this file, so no daily was made")
        }
        let natural = vTrack.naturalSize
        let srcW = Int(abs(natural.width).rounded()), srcH = Int(abs(natural.height).rounded())
        guard srcW > 0, srcH > 0 else { return .failed("\(Self.cantRead) the picture size of this file") }
        let orient = Self.orientation(vTrack.preferredTransform)
        let sideways = orient == .left || orient == .right
        let out = Self.outputSize(width: sideways ? srcH : srcW, height: sideways ? srcW : srcH)
        let fps = Double(vTrack.nominalFrameRate) > 0 ? Double(vTrack.nominalFrameRate) : 30

        // The colour the report would read (stream tags, metadata, Sony sidecar) decides the look.
        let ext = url.pathExtension
        let probe = OffloadReport.analyze(OffloadReport.Clip(rel: url.lastPathComponent, size: 0, hash: "", kind: .video,
                                                             container: ext.uppercased()),
                                          path: clip, thumbnail: false, look: settings.look)
        let plan = LookTransform.plan(info: probe.colorInfo, setting: settings.look)
        var notes: [String] = []
        switch plan.outcome {
        case .untouched: break
        case .rec709(let c): notes.append("\(c) shown with a Rec.709 look")
        case .userLUT(let n): notes.append("through \(n)")
        case .hdrToSDR(let c): notes.append("\(c) tone mapped to SDR")
        case .shownAsShot(let c): notes.append("\(c) shown as shot (no published conversion)")
        case .lutUnreadable(let n): notes.append("couldn't read \(n), shown as shot")
        }

        let tcStart = TimecodeRead.start(asset)
        let burn = BurnIns(width: out.width, height: out.height,
                           name: settings.burnName ? url.deletingPathExtension().lastPathComponent : nil,
                           text: settings.text.trimmingCharacters(in: .whitespaces),
                           date: settings.burnDate ? Self.dateText(made) : nil,
                           timecode: settings.burnTimecode ? (tcStart ?? TimecodeRead.Start(frame: 0, quanta: max(1, Int(fps.rounded())), dropFrame: false)) : nil,
                           fps: fps)
        if settings.burnTimecode && tcStart == nil { notes.append("no timecode in the clip, counted from 00:00:00:00") }

        // Reader: the picture as 8-bit BGRA (colour untouched: no transfer conversion is asked for), the first
        // sound track mixed to 48 kHz stereo PCM.
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            return .failed("\(Self.cantRead) this file (\(error.localizedDescription))")
        }
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return .failed("\(Self.cantRead) the video in this file") }
        reader.add(vOut)

        var stereo = AudioChannelLayout()
        stereo.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        let layoutData = withUnsafeBytes(of: &stereo) { Data($0) }
        var aOut: AVAssetReaderAudioMixOutput?
        if let aTrack = asset.tracks(withMediaType: .audio).first {
            let o = AVAssetReaderAudioMixOutput(audioTracks: [aTrack], audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: layoutData,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            o.alwaysCopiesSampleData = false
            if reader.canAdd(o) { reader.add(o); aOut = o } else { notes.append("the sound couldn't be read") }
        }

        guard reader.startReading() else {
            return .failed("\(Self.cantRead) this file (\(reader.error?.localizedDescription ?? "unknown error"))")
        }
        var firstPicture: CMSampleBuffer?
        while let s = vOut.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(s) != nil { firstPicture = s; break }
        }
        guard let firstVideo = firstPicture else {
            let why = reader.error?.localizedDescription ?? "no pictures"
            reader.cancelReading()
            return .failed("\(Self.cantRead) the video in this file (\(why))")
        }
        if isCancelled { reader.cancelReading(); return .stopped }

        // Writer.
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: URL(fileURLWithPath: temp), fileType: .mp4) } catch {
            reader.cancelReading()
            return .failed("Couldn't start the daily (\(error.localizedDescription))")
        }
        writer.shouldOptimizeForNetworkUse = true          // moov first: plays while it downloads from a share link
        // About 0.2 bits per pixel: ~10 Mb/s for 1080p25, ~12 Mb/s for 1080p30, held to 4–16 Mb/s.
        let rate = min(16_000_000, max(4_000_000, Int(Double(out.width * out.height) * fps * 0.2)))
        var vSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264.rawValue,
            AVVideoWidthKey: out.width,
            AVVideoHeightKey: out.height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: rate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int(fps.rounded())),
                AVVideoExpectedSourceFrameRateKey: max(1, Int(fps.rounded())),
            ] as [String: Any],
        ]
        // Tagged Rec.709 when the look made it display-referred; otherwise the source's tags travel with it.
        var tagged = vSettings
        tagged[AVVideoColorPropertiesKey] = [AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                                             AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                                             AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2]
        if plan.cube != nil, writer.canApply(outputSettings: tagged, forMediaType: .video) { vSettings = tagged }
        guard writer.canApply(outputSettings: vSettings, forMediaType: .video) else {
            reader.cancelReading()
            return .failed("This Mac can't write H.264 at \(out.width)×\(out.height)")
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: out.width,
            kCVPixelBufferHeightKey as String: out.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(vIn) else {
            reader.cancelReading()
            return .failed("Couldn't add the picture to the daily")
        }
        writer.add(vIn)

        var aIn: AVAssetWriterInput?
        if aOut != nil {
            let aSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVChannelLayoutKey: layoutData,
                AVEncoderBitRateKey: 160_000,
            ]
            if writer.canApply(outputSettings: aSettings, forMediaType: .audio) {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) { writer.add(input); aIn = input }
            }
            if aIn == nil { notes.append("no sound: this Mac couldn't encode AAC") }
        }

        guard writer.startWriting() else {
            reader.cancelReading()
            return .failed("Couldn't start writing the daily (\(writer.error?.localizedDescription ?? "unknown error"))")
        }
        let start = CMSampleBufferGetPresentationTimeStamp(firstVideo).isValid ? CMSampleBufferGetPresentationTimeStamp(firstVideo) : .zero
        writer.startSession(atSourceTime: start)
        let assetEnd = asset.duration
        let spanSeconds = assetEnd.isValid ? (assetEnd - start).seconds : 0
        let span = spanSeconds.isFinite && spanSeconds > 0.001 ? spanSeconds : 1

        let pump = Pump()
        let group = DispatchGroup()
        let stopFlag: () -> Bool = { [weak self] in self?.isCancelled ?? true }
        let cube = plan.cube
        let ctx = LookTransform.context
        let outRect = CGRect(x: 0, y: 0, width: out.width, height: out.height)

        func feed(_ input: AVAssetWriterInput, _ label: String, _ next: @escaping () -> Bool) {
            group.enter()
            let finished = Shared(false)
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "stowmap.dailies." + label)) {
                if finished.value { return }
                while input.isReadyForMoreMediaData {
                    if stopFlag() || pump.error != nil || !autoreleasepool(invoking: next) {
                        finished.value = true
                        if writer.status == .writing { input.markAsFinished() }
                        group.leave()
                        return
                    }
                }
            }
        }

        let videoState = Shared<CMSampleBuffer?>(firstVideo)
        feed(vIn, "video") {
            let sample: CMSampleBuffer
            if let p = videoState.value { sample = p; videoState.value = nil } else {
                guard let n = vOut.copyNextSampleBuffer() else { return false }
                sample = n
            }
            guard let image = CMSampleBufferGetImageBuffer(sample) else { return true }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard pts.isValid, !pump.lastPTS.isValid || pts > pump.lastPTS else { return true }

            // Look → orientation → scale → burn-ins, rendered straight into the encoder's buffer.
            var picture = CIImage(cvPixelBuffer: image, options: [.colorSpace: NSNull()])
            if let cube { picture = cube.apply(picture) }
            picture = picture.oriented(orient)
            picture = picture.transformed(by: CGAffineTransform(translationX: -picture.extent.minX, y: -picture.extent.minY))
            let pw = picture.extent.width, ph = picture.extent.height
            if pw > 0, ph > 0, Int(pw) != out.width || Int(ph) != out.height {
                let sy = CGFloat(out.height) / ph, sx = CGFloat(out.width) / pw
                if let f = CIFilter(name: "CILanczosScaleTransform") {
                    f.setValue(picture, forKey: kCIInputImageKey)
                    f.setValue(NSNumber(value: Double(sy)), forKey: kCIInputScaleKey)
                    f.setValue(NSNumber(value: Double(sx / sy)), forKey: kCIInputAspectRatioKey)
                    picture = f.outputImage ?? picture.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                } else {
                    picture = picture.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                }
            }
            let index = Int(((pts - start).seconds * fps).rounded())
            if let overlay = burn.image(frameIndex: index) { picture = overlay.composited(over: picture) }
            picture = picture.cropped(to: outRect)

            var fresh: CVPixelBuffer?
            guard let pool = adaptor.pixelBufferPool,
                  CVPixelBufferPoolCreatePixelBuffer(nil, pool, &fresh) == kCVReturnSuccess, let buffer = fresh else {
                pump.error = "Couldn't get a frame buffer from the encoder"
                return false
            }
            ctx.render(picture, to: buffer, bounds: outRect, colorSpace: nil)
            guard adaptor.append(buffer, withPresentationTime: pts) else {
                pump.error = "The encoder stopped (\(writer.error?.localizedDescription ?? "unknown error"))"
                return false
            }
            pump.lastPTS = pts
            pump.frames += 1
            progress((pts - start).seconds / span)
            return true
        }

        if let aIn, let aOut {
            feed(aIn, "audio") {
                guard let sample = aOut.copyNextSampleBuffer() else { return false }
                if CMSampleBufferGetNumSamples(sample) == 0 { return true }
                guard aIn.append(sample) else {
                    pump.error = "Couldn't write the sound (\(writer.error?.localizedDescription ?? "unknown error"))"
                    return false
                }
                return true
            }
        }

        // Wait for both inputs; a failed writer or a stop can't leave this thread hanging (as in Proxies.swift).
        var stopSeen: Date?
        var abandoned = false
        while group.wait(timeout: .now() + .milliseconds(200)) == .timedOut {
            if writer.status == .failed {
                pump.error = "The encoder stopped (\(writer.error?.localizedDescription ?? "unknown error"))"
                reader.cancelReading()
                abandoned = true
                break
            }
            if isCancelled {
                if let seen = stopSeen {
                    if Date().timeIntervalSince(seen) > 5 { abandoned = true; break }
                } else {
                    stopSeen = Date()
                    reader.cancelReading()
                }
            }
        }

        if isCancelled {
            if writer.status == .writing { writer.cancelWriting() }
            reader.cancelReading()
            return .stopped
        }
        if abandoned || pump.error != nil || reader.status == .failed {
            let why = pump.error ?? reader.error.map { "Reading stopped (\($0.localizedDescription))" } ?? "The encoder stopped"
            if writer.status == .writing { writer.cancelWriting() }
            reader.cancelReading()
            return .failed(why)
        }
        if assetEnd.isValid && assetEnd > start && (!pump.lastPTS.isValid || assetEnd > pump.lastPTS) {
            writer.endSession(atSourceTime: assetEnd)
        }
        let finishing = DispatchSemaphore(value: 0)
        writer.finishWriting { finishing.signal() }
        finishing.wait()
        guard writer.status == .completed else {
            return .failed("Couldn't finish the daily (\(writer.error?.localizedDescription ?? "unknown error"))")
        }
        var note = "\(out.width)×\(out.height) H.264"
        if !notes.isEmpty { note += "; " + notes.joined(separator: "; ") }
        return .ok(note)
    }

    static func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        return f.string(from: date)
    }
}

// MARK: - Burn-ins

/// Text boxes over the picture: clip name top left, timecode bottom right, custom text top right, date bottom
/// left. White text on a translucent black box. The fixed boxes are drawn once; the timecode each frame.
final class BurnIns {
    let width: Int
    let height: Int
    let timecode: TimecodeRead.Start?
    let fps: Double
    private let fontSize: CGFloat
    private let margin: CGFloat
    private var fixed: CIImage?

    init(width: Int, height: Int, name: String?, text: String?, date: String?, timecode: TimecodeRead.Start?, fps: Double) {
        self.width = width
        self.height = height
        self.timecode = timecode
        self.fps = fps
        fontSize = max(12, (CGFloat(min(width, height)) * 0.034).rounded())
        margin = max(8, (CGFloat(min(width, height)) * 0.03).rounded())
        var layer: CIImage?
        func add(_ s: String?, _ corner: Corner) {
            guard let s, !s.isEmpty, let box = BurnIns.box(s, size: fontSize, mono: false) else { return }
            let placed = place(box, corner)
            layer = layer.map { placed.composited(over: $0) } ?? placed
        }
        add(name, .topLeft)
        add(text, .topRight)
        add(date, .bottomLeft)
        fixed = layer
    }

    private enum Corner { case topLeft, topRight, bottomLeft, bottomRight }

    private func place(_ box: CIImage, _ corner: Corner) -> CIImage {
        let w = box.extent.width, h = box.extent.height
        let x: CGFloat, y: CGFloat                            // CoreImage: origin bottom left
        switch corner {
        case .topLeft: x = margin; y = CGFloat(height) - margin - h
        case .topRight: x = CGFloat(width) - margin - w; y = CGFloat(height) - margin - h
        case .bottomLeft: x = margin; y = margin
        case .bottomRight: x = CGFloat(width) - margin - w; y = margin
        }
        return box.transformed(by: CGAffineTransform(translationX: x.rounded(), y: y.rounded()))
    }

    /// The overlay for one frame, or nil when there's nothing to burn in.
    func image(frameIndex: Int) -> CIImage? {
        guard let tc = timecode else { return fixed }
        let text = OffloadReport.timecode(frame: tc.frame + Int64(max(0, frameIndex)), quanta: tc.quanta, dropFrame: tc.dropFrame)
        guard let box = BurnIns.box(text, size: fontSize, mono: true) else { return fixed }
        let placed = place(box, .bottomRight)
        return fixed.map { placed.composited(over: $0) } ?? placed
    }

    /// One line of white text on a rounded translucent black box, as a CIImage at the origin.
    static func box(_ s: String, size: CGFloat, mono: Bool) -> CIImage? {
        let font = CTFontCreateWithName((mono ? "Menlo-Bold" : "Helvetica-Bold") as CFString, size, nil)
        let white = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): white,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let textW = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let padX = (size * 0.45).rounded(), padY = (size * 0.25).rounded()
        let w = Int((textW + padX * 2).rounded(.up)), h = Int((ascent + descent + padY * 2).rounded(.up))
        guard w > 0, h > 0, w < 8000,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: w, height: h)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.55))
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: size * 0.25, cornerHeight: size * 0.25, transform: nil))
        ctx.fillPath()
        ctx.textPosition = CGPoint(x: padX, y: padY + descent)
        CTLineDraw(line, ctx)
        guard let cg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cg, options: [.colorSpace: NSNull()])
    }
}

// MARK: - Cloud folders

/// Folders a sync app uploads from: ~/Library/CloudStorage (Google Drive, Dropbox, OneDrive, Box…) and
/// iCloud Drive. Only listed, never contacted.
enum CloudFolders {
    struct Place: Identifiable, Hashable {
        var id: String { path }
        let service: String         // "Google Drive"
        let label: String           // "Google Drive" or "Google Drive (work)"
        let path: String
    }

    static func service(forFolderName name: String) -> String? {
        let n = name.lowercased()
        if n.hasPrefix("googledrive") { return "Google Drive" }
        if n.hasPrefix("dropbox") { return "Dropbox" }
        if n.hasPrefix("onedrive") { return "OneDrive" }
        if n.hasPrefix("box") { return "Box" }
        return nil
    }

    static func list() -> [Place] {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        var out: [Place] = []
        let storage = (home as NSString).appendingPathComponent("Library/CloudStorage")
        for name in ((try? fm.contentsOfDirectory(atPath: storage)) ?? []).sorted() where !name.hasPrefix(".") {
            guard let service = service(forFolderName: name) else { continue }
            var path = (storage as NSString).appendingPathComponent(name)
            // Google Drive keeps the user's files in "My Drive" (localised names vary; take it when present).
            let myDrive = (path as NSString).appendingPathComponent("My Drive")
            if service == "Google Drive", fm.fileExists(atPath: myDrive) { path = myDrive }
            // "OneDrive-Personal", "GoogleDrive-name@example.com": the part after the dash tells accounts apart.
            var label = service
            if let dash = name.firstIndex(of: "-") {
                let extra = name[name.index(after: dash)...]
                if !extra.isEmpty { label += " (\(extra))" }
            }
            out.append(Place(service: service, label: label, path: path))
        }
        let iCloud = (home as NSString).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
        if fm.fileExists(atPath: iCloud) { out.append(Place(service: "iCloud Drive", label: "iCloud Drive", path: iCloud)) }
        return out
    }

    /// The sync service a path sits under, if any.
    static func service(for path: String) -> String? {
        let home = NSHomeDirectory()
        let storage = (home as NSString).appendingPathComponent("Library/CloudStorage") + "/"
        if path.hasPrefix(storage) {
            let rest = path.dropFirst(storage.count)
            let first = rest.split(separator: "/").first.map(String.init) ?? ""
            return service(forFolderName: first) ?? "cloud"
        }
        if path.hasPrefix((home as NSString).appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")) {
            return "iCloud Drive"
        }
        return nil
    }
}
