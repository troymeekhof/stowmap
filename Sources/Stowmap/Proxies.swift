import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import VideoToolbox

// Proxy media for DaVinci Resolve.
//
// How Resolve finds proxies (Resolve 18.5 and later, including 19 and 20). This is the layout Blackmagic
// Proxy Generator writes, and Resolve looks for it whenever camera originals are imported:
//
//     /Card/A001/C0001.mov            the original
//     /Card/A001/Proxy/C0001.mov      its proxy
//
//  - The proxy sits in a subfolder named "Proxy" inside the folder that holds the original clip.
//  - Same base file name. The extension may differ (originals can be .mp4, .mxf, .braw...); we write .mov.
//  - Same start timecode, same duration and same frame rate. Resolution and codec may differ; that's the point.
//    A clip with no timecode track is matched on name and duration (both start at 00:00:00:00).
//  - Resolve attaches it automatically on import. Playback > Proxy Handling (Resolve 18.5+: "Prefer Proxies",
//    the default, vs "Prefer Camera Originals" / "Disable All Proxies") decides which is played.
//  - If a clip was imported before its proxy existed, or the match failed, select the clips in the Media Pool,
//    right-click > Link Proxy Media… (Resolve 18+: "Link Full Resolution Media" is the reverse), and pick the
//    Proxy folder. Resolve's Proxy column shows the proxy's size when it is linked.
//  - Resolve renders from the camera originals, never the proxies, so proxy quality only affects the edit.
//  - Two originals with the same base name in one folder (C0001.mov and C0001.mp4) would share one proxy name;
//    the second is reported as already having a proxy.
//
// Camera raw formats (BRAW, R3D, ARRIRAW, Canon RAW, CinemaDNG) are skipped: Resolve decodes them natively,
// usually at reduced debayer resolution, so proxies add little, and AVFoundation can't read most of them anyway.
//
// The originals are only ever opened for reading. The proxy is written under a temporary name and renamed
// once complete, and the temporary file is removed on failure or when stopped.

struct ProxyResult: Identifiable, Sendable {
    enum Outcome: Sendable { case made, alreadyHad, native, unreadable, failed, stopped }
    let id = UUID()
    let clip: String
    let outcome: Outcome
    let note: String
    var name: String { (clip as NSString).lastPathComponent }
}

/// Makes Resolve-ready proxies, one clip at a time. `run` blocks; call it off the main thread.
final class ProxyMaker: @unchecked Sendable {
    struct Progress: Sendable {
        var listing = true          // still looking for clips
        var clipIndex = 0           // the clip being worked on (0-based)
        var clipCount = 0           // clips found so far / in total
        var clipName = ""
        var clipFraction = 0.0
        var overall = 0.0           // all clips, weighted by duration
    }

    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v", "mxf", "3gp", "qt"]
    static let rawExtensions: Set<String> = ["braw", "r3d", "ari", "arx", "crm"]
    static let partialSuffix = ".stowmap-partial"

    let settings: ProxySettings
    private let lock = NSLock()
    private var cancelled = false
    /// Set by the self-test to force several clips at once on a small machine.
    var lanesOverride: Int?
    private var state = Progress()
    private var done: [ProxyResult] = []

    init(settings: ProxySettings) {
        self.settings = settings
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }

    var progress: Progress { lock.lock(); defer { lock.unlock() }; return state }
    /// What has finished so far, in order.
    var results: [ProxyResult] { lock.lock(); defer { lock.unlock() }; return done }

    private func update(_ change: (inout Progress) -> Void) {
        lock.lock(); change(&state); lock.unlock()
    }

    // MARK: paths

    static func proxyFolder(for clip: String) -> String {
        ((clip as NSString).deletingLastPathComponent as NSString).appendingPathComponent("Proxy")
    }

    static func proxyPath(for clip: String) -> String {
        let base = ((clip as NSString).lastPathComponent as NSString).deletingPathExtension
        return (proxyFolder(for: clip) as NSString).appendingPathComponent(base + ".mov")
    }

    /// A proxy Resolve would link already sits in the Proxy folder (any of the usual containers).
    static func existingProxy(for clip: String) -> String? {
        let base = ((clip as NSString).lastPathComponent as NSString).deletingPathExtension
        let folder = proxyFolder(for: clip)
        for ext in ["mov", "mxf", "mp4", "MOV", "MXF", "MP4"] {
            let p = (folder as NSString).appendingPathComponent(base + "." + ext)
            if FileManager.default.fileExists(atPath: p) { return p }
        }
        return nil
    }

    /// Video files under the roots (a root may also be a single file). Folders named "Proxy", hidden
    /// files and packages are skipped. Camera raw files are included so they can be reported; a folder of
    /// CinemaDNG frames is listed once, by its first frame.
    static func clips(under roots: [String], keepGoing: () -> Bool, found: (Int) -> Void = { _ in }) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        var seen = Set<String>()
        var dngFolders = Set<String>()
        func consider(_ path: String) {
            let name = (path as NSString).lastPathComponent
            if name.hasPrefix(".") || name.hasSuffix(partialSuffix) { return }
            let ext = (name as NSString).pathExtension.lowercased()
            if ext == "dng" {
                let folder = (path as NSString).deletingLastPathComponent
                guard !dngFolders.contains(folder) else { return }
                dngFolders.insert(folder)
            } else if !videoExtensions.contains(ext) && !rawExtensions.contains(ext) {
                return
            }
            if seen.insert(path).inserted { out.append(path) }
        }
        for root in roots {
            var isDir: ObjCBool = false
            guard keepGoing(), fm.fileExists(atPath: root, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { consider(root); continue }
            if (root as NSString).lastPathComponent.caseInsensitiveCompare("Proxy") == .orderedSame { continue }
            let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
            guard let walker = fm.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: keys,
                                             options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                             errorHandler: { _, _ in true }) else { continue }
            for case let url as URL in walker {
                if !keepGoing() { break }
                let rv = try? url.resourceValues(forKeys: Set(keys))
                if rv?.isDirectory == true {
                    if url.lastPathComponent.caseInsensitiveCompare("Proxy") == .orderedSame { walker.skipDescendants() }
                    continue
                }
                if rv?.isRegularFile == true {
                    consider(url.path)
                    if out.count % 20 == 0 { found(out.count) }
                }
            }
        }
        found(out.count)
        return out.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// The proxy's frame size: the chosen fraction (or height) of the stored size, aspect kept, even numbers.
    /// The 1080 and 720 sizes never enlarge a smaller clip.
    static func outputSize(width: Int, height: Int, size: ProxySettings.Size) -> (width: Int, height: Int) {
        func even(_ v: Double) -> Int { max(2, Int((v / 2).rounded()) * 2) }
        let w = Double(width), h = Double(height)
        switch size {
        case .half: return (even(w / 2), even(h / 2))
        case .quarter: return (even(w / 4), even(h / 4))
        case .hd1080, .hd720:
            let target = size == .hd1080 ? 1080.0 : 720.0
            guard h > target else { return (even(w), even(h)) }
            return (even(w * target / h), even(target))
        }
    }

    // MARK: run

    /// Makes a proxy for each clip, several at once (see `lanes`). Returns one result per clip (clips not reached after a stop
    /// are left out).
    func run(_ clips: [String]) -> [ProxyResult] {
        update { $0.listing = false; $0.clipCount = clips.count; $0.overall = 0 }
        // Weight each clip by its running time so the overall bar moves evenly.
        var weights: [Double] = []
        for c in clips {
            if isCancelled { break }
            let ext = (c as NSString).pathExtension.lowercased()
            if Self.rawExtensions.contains(ext) || ext == "dng" || Self.existingProxy(for: c) != nil {
                weights.append(0.05)
            } else {
                let d = AVURLAsset(url: URL(fileURLWithPath: c)).duration.seconds
                weights.append(d.isFinite && d > 0 ? d : 1)
            }
        }
        let total = max(0.0001, weights.reduce(0, +))
        let lanes = max(1, min(clips.count, lanesOverride ?? Self.lanes(for: clips)))
        let tally = NSLock()
        var next = 0
        var finishedWeight = 0.0
        var partial: [Int: Double] = [:]          // clip index → its own fraction, while it renders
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
        return results
    }

    private enum Attempt {
        case ok(String)
        case retry(String)          // failed before any frame was written; another pixel format may work
        case failed(String)
        case stopped
    }

    private func makeOne(_ clip: String, progress: @escaping (Double) -> Void) -> ProxyResult {
        let ext = (clip as NSString).pathExtension.lowercased()
        if Self.rawExtensions.contains(ext) || ext == "dng" {
            return ProxyResult(clip: clip, outcome: .native, note: "Resolve reads these natively; no proxy made")
        }
        if Self.existingProxy(for: clip) != nil {
            return ProxyResult(clip: clip, outcome: .alreadyHad, note: "already had a proxy")
        }
        let fm = FileManager.default
        let folder = Self.proxyFolder(for: clip)
        let final = Self.proxyPath(for: clip)
        let temp = final + Self.partialSuffix
        let madeFolder: Bool
        do { madeFolder = try Self.claimFolder(folder) } catch {
            return ProxyResult(clip: clip, outcome: .failed,
                               note: "Couldn't make a Proxy folder beside it (\(error.localizedDescription))")
        }
        defer { Self.releaseFolder(folder, made: madeFolder) }
        func tidy() { try? fm.removeItem(atPath: temp) }

        let formats: [OSType] = settings.codec == .h264
            ? [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_32BGRA]
            : [kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_422YpCbCr10,
               kCVPixelFormatType_422YpCbCr8, kCVPixelFormatType_32BGRA]
        var outcome = Attempt.failed("macOS couldn't read it")
        for format in formats {
            try? fm.removeItem(atPath: temp)
            outcome = encode(clip, to: temp, pixelFormat: format, progress: progress)
            if case .retry = outcome { continue }
            break
        }
        switch outcome {
        case .ok(let note):
            do {
                if fm.fileExists(atPath: final) {
                    tidy()
                    return ProxyResult(clip: clip, outcome: .alreadyHad, note: "already had a proxy")
                }
                try fm.moveItem(atPath: temp, toPath: final)
                return ProxyResult(clip: clip, outcome: .made, note: note)
            } catch {
                tidy()
                return ProxyResult(clip: clip, outcome: .failed, note: "Couldn't give the proxy its name (\(error.localizedDescription))")
            }
        case .stopped:
            tidy()
            return ProxyResult(clip: clip, outcome: .stopped, note: "Stopped")
        case .retry(let why), .failed(let why):
            tidy()
            let unreadable = why.hasPrefix(Self.cantRead)
            return ProxyResult(clip: clip, outcome: unreadable ? .unreadable : .failed, note: why)
        }
    }

    private static let cantRead = "macOS can't read"

    // Several clips render at once, often into the same Proxy folder. The folder is made once, and an
    // empty one this run made is removed only after the last clip using it has finished.
    private static let folderLock = NSLock()
    private static var folderUsers: [String: Int] = [:]
    private static var foldersMade = Set<String>()

    private static func claimFolder(_ folder: String) throws -> Bool {
        folderLock.lock(); defer { folderLock.unlock() }
        var made = false
        if !FileManager.default.fileExists(atPath: folder) {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            foldersMade.insert(folder)
            made = true
        }
        folderUsers[folder, default: 0] += 1
        return made
    }

    private static func releaseFolder(_ folder: String, made: Bool) {
        folderLock.lock(); defer { folderLock.unlock() }
        let left = (folderUsers[folder] ?? 1) - 1
        if left > 0 { folderUsers[folder] = left; return }
        folderUsers[folder] = nil
        if foldersMade.remove(folder) != nil,
           let items = try? FileManager.default.contentsOfDirectory(atPath: folder), items.isEmpty {
            try? FileManager.default.removeItem(atPath: folder)
        }
    }

    /// How many clips to render at once. One clip's decode, scale and encode chain leaves most of the
    /// media engines idle, so fast local drives get three at a time and other drives two; Macs with fewer
    /// cores (where ProRes may be encoded in software) get fewer.
    static func lanes(for clips: [String]) -> Int {
        guard clips.count > 1 else { return 1 }
        let fast = clips.first.flatMap { Hardware.expected(forPath: $0) }.map { $0.mbps >= 300 } ?? false
        // Each lane decodes, scales and encodes on its own; the media engines and GPU take several at once.
        let byCores = max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
        return max(1, min(clips.count, fast ? 4 : 2, byCores))
    }

    /// Shared between the writer callbacks and the thread waiting on them.
    private final class Pump: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: String?
        var frames = 0               // video frames written (touched only on the video queue until the end)
        var lastPTS = CMTime.invalid
        var error: String? {
            get { lock.lock(); defer { lock.unlock() }; return _error }
            set { lock.lock(); if _error == nil { _error = newValue }; lock.unlock() }
        }
    }

    /// One attempt at one clip, decoding to `pixelFormat`.
    private func encode(_ clip: String, to temp: String, pixelFormat: OSType, progress: @escaping (Double) -> Void) -> Attempt {
        let asset = AVURLAsset(url: URL(fileURLWithPath: clip), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let vTrack = asset.tracks(withMediaType: .video).first else {
            return .failed("\(Self.cantRead) the video in this file, so no proxy was made")
        }
        let natural = vTrack.naturalSize
        let srcW = Int(abs(natural.width).rounded()), srcH = Int(abs(natural.height).rounded())
        guard srcW > 0, srcH > 0 else { return .failed("\(Self.cantRead) the picture size of this file") }
        let out = Self.outputSize(width: srcW, height: srcH, size: settings.size)
        let vDesc = (vTrack.formatDescriptions.first as CFTypeRef?).map { $0 as! CMFormatDescription }

        // Reader: the picture decoded to a format the encoder takes, every audio track as plain PCM,
        // and the timecode track as it is.
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch {
            return .failed("\(Self.cantRead) this file (\(error.localizedDescription))")
        }
        let vOut = AVAssetReaderTrackOutput(track: vTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return .retry("\(Self.cantRead) the video in this file") }
        reader.add(vOut)

        var audioOuts: [AVAssetReaderTrackOutput] = []
        var notes: [String] = []
        for a in asset.tracks(withMediaType: .audio) {
            var bits = 16
            if let d = (a.formatDescriptions.first as CFTypeRef?).map({ $0 as! CMAudioFormatDescription }),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(d)?.pointee, asbd.mBitsPerChannel > 16 {
                bits = 24
            }
            // Sample rate and channel count are left out, so each track keeps its own.
            let o = AVAssetReaderTrackOutput(track: a, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: bits,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ])
            o.alwaysCopiesSampleData = false
            if reader.canAdd(o) { reader.add(o); audioOuts.append(o) } else { notes.append("an audio track macOS can't read was left out") }
        }

        var tcOut: AVAssetReaderTrackOutput?
        var tcHint: CMFormatDescription?
        if let t = asset.tracks(withMediaType: .timecode).first,
           let d = (t.formatDescriptions.first as CFTypeRef?).map({ $0 as! CMFormatDescription }) {
            let o = AVAssetReaderTrackOutput(track: t, outputSettings: nil)
            if reader.canAdd(o) { reader.add(o); tcOut = o; tcHint = d }
        }

        guard reader.startReading() else {
            return .retry("\(Self.cantRead) this file (\(reader.error?.localizedDescription ?? "unknown error"))")
        }
        // The first picture comes out before anything is written, so a decoder that can't produce this
        // pixel format is found before a file exists.
        var firstPicture: CMSampleBuffer?
        while let s = vOut.copyNextSampleBuffer() {
            if CMSampleBufferGetImageBuffer(s) != nil { firstPicture = s; break }
        }
        guard let firstVideo = firstPicture else {
            let why = reader.error?.localizedDescription ?? "no pictures"
            reader.cancelReading()
            return .retry("\(Self.cantRead) the video in this file (\(why))")
        }
        var firstAudio: [CMSampleBuffer?] = []
        for o in audioOuts { firstAudio.append(o.copyNextSampleBuffer()) }
        let firstTC = tcOut?.copyNextSampleBuffer()
        if isCancelled { reader.cancelReading(); return .stopped }

        // Writer.
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: URL(fileURLWithPath: temp), fileType: .mov) } catch {
            reader.cancelReading()
            return .failed("Couldn't start the proxy file (\(error.localizedDescription))")
        }
        writer.shouldOptimizeForNetworkUse = false

        var vSettings: [String: Any] = [AVVideoWidthKey: out.width, AVVideoHeightKey: out.height]
        let fps = Double(vTrack.nominalFrameRate) > 0 ? Double(vTrack.nominalFrameRate) : 30
        switch settings.codec {
        case .proResProxy: vSettings[AVVideoCodecKey] = AVVideoCodecType.proRes422Proxy.rawValue
        case .proResLT: vSettings[AVVideoCodecKey] = AVVideoCodecType.proRes422LT.rawValue
        case .h264:
            vSettings[AVVideoCodecKey] = AVVideoCodecType.h264.rawValue
            // About 0.15 bits per pixel: ~9 Mb/s for 1080p30, ~2.5 Mb/s for 960x540 at 30.
            let rate = min(40_000_000, max(1_500_000, Int(Double(out.width * out.height) * fps * 0.15)))
            vSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoAverageBitRateKey: rate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: max(1, Int(fps.rounded())),     // a keyframe each second scrubs well
                AVVideoExpectedSourceFrameRateKey: max(1, Int(fps.rounded())),
            ] as [String: Any]
        }
        // Keep the source's colour tags (Rec. 709, Rec. 2020 HLG/PQ...) when the encoder accepts them.
        if let vDesc, let color = Self.colorProperties(vDesc) {
            var tagged = vSettings
            tagged[AVVideoColorPropertiesKey] = color
            if writer.canApply(outputSettings: tagged, forMediaType: .video) { vSettings = tagged }
        }
        guard writer.canApply(outputSettings: vSettings, forMediaType: .video) else {
            reader.cancelReading()
            return .failed("This Mac can't write \(settings.codec.title) at \(out.width)×\(out.height)")
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = vTrack.preferredTransform
        if vTrack.naturalTimeScale > 0 { vIn.mediaTimeScale = vTrack.naturalTimeScale }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: out.width,
            kCVPixelBufferHeightKey as String: out.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(vIn) else {
            reader.cancelReading()
            return .failed("Couldn't add the picture to the proxy file")
        }
        writer.add(vIn)

        var audioIns: [AVAssetWriterInput?] = []
        for (i, sample) in firstAudio.enumerated() {
            guard let first = sample, let hint = CMSampleBufferGetFormatDescription(first) else { audioIns.append(nil); continue }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: hint)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) { writer.add(input); audioIns.append(input) } else {
                audioIns.append(nil)
                notes.append("audio track \(i + 1) couldn't be written")
            }
        }

        var tcIn: AVAssetWriterInput?
        if let tcHint, firstTC != nil {
            let input = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: tcHint)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                let kind = AVAssetTrack.AssociationType.timecode.rawValue
                if vIn.canAddTrackAssociation(withTrackOf: input, type: kind) {
                    vIn.addTrackAssociation(withTrackOf: input, type: kind)
                }
                tcIn = input
            } else {
                notes.append("the timecode couldn't be copied")
            }
        }

        guard writer.startWriting() else {
            reader.cancelReading()
            return .failed("Couldn't start writing the proxy (\(writer.error?.localizedDescription ?? "unknown error"))")
        }
        // Start where the earliest sample starts, so the proxy has the original's timing exactly.
        var earliest = CMSampleBufferGetPresentationTimeStamp(firstVideo)
        for s in firstAudio.compactMap({ $0 }) + [firstTC].compactMap({ $0 }) {
            let t = CMSampleBufferGetPresentationTimeStamp(s)
            if t.isValid && (!earliest.isValid || t < earliest) { earliest = t }
        }
        let start = earliest.isValid ? earliest : .zero
        writer.startSession(atSourceTime: start)
        let assetEnd = asset.duration
        let spanSeconds = assetEnd.isValid ? (assetEnd - start).seconds : 0
        let span = spanSeconds.isFinite && spanSeconds > 0.001 ? spanSeconds : 1

        // Scaling (and any conversion) through VideoToolbox, cropping to the clean aperture when one is set.
        var newSession: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &newSession) == noErr,
              let transferSession = newSession else {
            writer.cancelWriting()
            reader.cancelReading()
            return .failed("Couldn't set up scaling")
        }
        _ = VTSessionSetProperty(transferSession, key: kVTPixelTransferPropertyKey_ScalingMode,
                                 value: kVTScalingMode_CropSourceToCleanAperture)
        defer { VTPixelTransferSessionInvalidate(transferSession) }

        let pump = Pump()
        let group = DispatchGroup()
        let stopFlag: () -> Bool = { [weak self] in self?.isCancelled ?? true }

        /// Feeds one writer input from its source until the source runs dry, it fails, or the job stops.
        func feed(_ input: AVAssetWriterInput, _ label: String, _ next: @escaping () -> Bool) {
            group.enter()
            let finished = Shared(false)
            input.requestMediaDataWhenReady(on: DispatchQueue(label: "stowmap.proxy." + label)) {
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

        // Video: every decoded frame at its own time. Frames that don't move forward in time (seen in some
        // variable-frame-rate phone clips) are passed over rather than stopping the encoder.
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
            var buffer: CVPixelBuffer = image
            if CVPixelBufferGetWidth(image) != out.width || CVPixelBufferGetHeight(image) != out.height
                || CVPixelBufferGetPixelFormatType(image) != pixelFormat {
                var fresh: CVPixelBuffer?
                guard let pool = adaptor.pixelBufferPool,
                      CVPixelBufferPoolCreatePixelBuffer(nil, pool, &fresh) == kCVReturnSuccess, let made = fresh else {
                    pump.error = "Couldn't get a frame buffer from the encoder"
                    return false
                }
                guard VTPixelTransferSessionTransferImage(transferSession, from: image, to: made) == noErr else {
                    pump.error = "Couldn't scale a frame"
                    return false
                }
                for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] {
                    if let v = CVBufferCopyAttachment(image, key, nil) {
                        CVBufferSetAttachment(made, key, v, .shouldPropagate)
                    }
                }
                buffer = made
            }
            guard adaptor.append(buffer, withPresentationTime: pts) else {
                pump.error = "The encoder stopped (\(writer.error?.localizedDescription ?? "unknown error"))"
                return false
            }
            pump.lastPTS = pts
            pump.frames += 1
            progress((pts - start).seconds / span)
            return true
        }

        for (i, slot) in audioIns.enumerated() {
            guard let input = slot else { continue }
            let src = audioOuts[i]
            let pending = Shared<CMSampleBuffer?>(firstAudio[i])
            feed(input, "audio\(i)") {
                let sample: CMSampleBuffer
                if let p = pending.value { sample = p; pending.value = nil } else {
                    guard let n = src.copyNextSampleBuffer() else { return false }
                    sample = n
                }
                if CMSampleBufferGetNumSamples(sample) == 0 { return true }
                guard input.append(sample) else {
                    pump.error = "Couldn't write the sound (\(writer.error?.localizedDescription ?? "unknown error"))"
                    return false
                }
                return true
            }
        }

        if let tcIn, let tcOut {
            let pending = Shared<CMSampleBuffer?>(firstTC)
            feed(tcIn, "timecode") {
                let sample: CMSampleBuffer
                if let p = pending.value { sample = p; pending.value = nil } else {
                    guard let n = tcOut.copyNextSampleBuffer() else { return false }
                    sample = n
                }
                guard tcIn.append(sample) else {
                    pump.error = "Couldn't copy the timecode (\(writer.error?.localizedDescription ?? "unknown error"))"
                    return false
                }
                return true
            }
        }

        // Wait for every input to finish. A failed writer never asks for more data, and a stop
        // unblocks the reader, so neither can hang this thread.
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
            return pump.frames == 0 ? .retry(why) : .failed(why)
        }
        if assetEnd.isValid && assetEnd > start && (!pump.lastPTS.isValid || assetEnd > pump.lastPTS) {
            writer.endSession(atSourceTime: assetEnd)
        }
        let finishing = DispatchSemaphore(value: 0)
        writer.finishWriting { finishing.signal() }
        finishing.wait()
        guard writer.status == .completed else {
            return .failed("Couldn't finish the proxy (\(writer.error?.localizedDescription ?? "unknown error"))")
        }
        var note = "\(out.width)×\(out.height) \(settings.codec.title)"
        if tcIn == nil { note += ", no timecode in the original" }
        if !notes.isEmpty { note += "; " + notes.joined(separator: "; ") }
        return .ok(note)
    }

    /// The source's colour tags as writer settings, when all three are known.
    private static func colorProperties(_ desc: CMFormatDescription) -> [String: Any]? {
        guard let p = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String,
              let t = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
              let m = CMFormatDescriptionGetExtension(desc, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix) as? String
        else { return nil }
        return [AVVideoColorPrimariesKey: p, AVVideoTransferFunctionKey: t, AVVideoYCbCrMatrixKey: m]
    }
}
