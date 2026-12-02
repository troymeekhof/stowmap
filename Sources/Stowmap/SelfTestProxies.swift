import Foundation
import AVFoundation
import CoreMedia
import CoreVideo

// Self-test for Resolve proxies: makes a 2-second 640x360 clip with a timecode track (01:00:00:00 at 25 fps)
// and stereo sound, runs ProxyMaker on it, and checks what Resolve needs to link the proxy: Proxy/<name>.mov,
// the same length and start timecode, the expected frame size, and the sound kept.

enum ProxyTests {
    static let fps: Int32 = 25
    static let frames = 50                    // 2 seconds
    static let startFrame: Int32 = 90_000     // 01:00:00:00 at 25 fps

    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dirA = base + "/proxies/A001", dirB = base + "/proxies/B001"
        for d in [dirA, dirB] { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
        let clipA = dirA + "/C0001.mov", clipB = dirB + "/C0001.mov"
        guard let codec = makeClip(at: clipA) else {
            check(false, "proxies: made a test clip with timecode and stereo sound")
            return
        }
        try? fm.copyItem(atPath: clipA, toPath: clipB)
        let source = AVURLAsset(url: URL(fileURLWithPath: clipA))
        check(timecodeFrame(source) == Int(startFrame), "proxies: the \(codec) test clip starts at 01:00:00:00")

        // ProRes Proxy and H.264. ProRes encoding should be on every Mac with macOS 13, but a CI virtual
        // machine may lack it; at least one of the two has to work, and whatever is made has to be right.
        var working = 0
        for (dir, clip, c) in [(dirA, clipA, ProxySettings.Codec.proResProxy), (dirB, clipB, ProxySettings.Codec.h264)] {
            var s = ProxySettings()
            s.enabled = true
            s.size = .quarter
            s.codec = c
            let listed = ProxyMaker.clips(under: [dir], keepGoing: { true })
            check(onlyClip(listed), "proxies: the listing finds the one clip (\(c.title))")
            let results = ProxyMaker(settings: s).run(listed)
            guard let r = results.first, r.outcome == .made else {
                print("INFO  proxies: no \(c.title) proxy on this Mac: \(results.first?.note ?? "no result")")
                check(!fm.fileExists(atPath: ProxyMaker.proxyPath(for: clip) + ProxyMaker.partialSuffix),
                      "proxies: a failed \(c.title) proxy leaves no partial file")
                continue
            }
            let proxyPath = dir + "/Proxy/C0001.mov"
            let exists = fm.fileExists(atPath: proxyPath)
            check(exists, "proxies: \(c.title) proxy written to Proxy/C0001.mov")
            guard exists else { continue }
            let proxy = AVURLAsset(url: URL(fileURLWithPath: proxyPath))
            let frame = 1.0 / Double(fps)
            let durOK = abs(proxy.duration.seconds - source.duration.seconds) <= frame + 0.0001
            check(durOK, "proxies: \(c.title) proxy is as long as the clip (\(proxy.duration.seconds)s vs \(source.duration.seconds)s)")
            let tc = timecodeFrame(proxy)
            check(tc == Int(startFrame), "proxies: \(c.title) proxy starts at 01:00:00:00 (frame \(tc.map { String($0) } ?? "none"))")
            let size = proxy.tracks(withMediaType: .video).first?.naturalSize ?? .zero
            check(Int(size.width) == 160 && Int(size.height) == 90, "proxies: \(c.title) proxy is 160x90 (\(Int(size.width))x\(Int(size.height)))")
            let rate = proxy.tracks(withMediaType: .video).first?.nominalFrameRate ?? 0
            check(abs(Double(rate) - Double(fps)) < 0.05, "proxies: \(c.title) proxy keeps 25 fps (\(rate))")
            let channels = audioChannels(proxy)
            check(channels == 2, "proxies: \(c.title) proxy keeps stereo sound (\(channels) channels)")
            let clean = ((try? fm.contentsOfDirectory(atPath: dir + "/Proxy")) ?? []).filter { $0.hasSuffix(ProxyMaker.partialSuffix) }.isEmpty
            check(clean, "proxies: no partial files left beside the \(c.title) proxy")
            if durOK && tc == Int(startFrame) && channels == 2 && Int(size.width) == 160 { working += 1 }

            // Again: the Proxy folder isn't listed as clips, and the existing proxy is left alone.
            let again = ProxyMaker.clips(under: [dir], keepGoing: { true })
            check(onlyClip(again), "proxies: the Proxy folder is skipped when listing")
            let second = ProxyMaker(settings: s).run(again)
            check(second.first?.outcome == .alreadyHad, "proxies: a second run reports \"already had a proxy\"")
        }
        check(working > 0, "proxies: at least one proxy codec works on this Mac")

        // Camera raw is noted, not converted; a stop before starting makes nothing.
        let rawDir = base + "/proxies/R001"
        try? fm.createDirectory(atPath: rawDir, withIntermediateDirectories: true)
        fm.createFile(atPath: rawDir + "/A001_C001.braw", contents: Data(repeating: 0, count: 64))
        let raw = ProxyMaker(settings: ProxySettings()).run(ProxyMaker.clips(under: [rawDir], keepGoing: { true }))
        check(raw.count == 1 && raw.first?.outcome == .native && !fm.fileExists(atPath: rawDir + "/Proxy"),
              "proxies: BRAW is left to Resolve, with a note")
        let stopDir = base + "/proxies/S001"
        try? fm.createDirectory(atPath: stopDir, withIntermediateDirectories: true)
        try? fm.copyItem(atPath: clipA, toPath: stopDir + "/C0002.mov")
        let stopped = ProxyMaker(settings: ProxySettings())
        stopped.cancel()
        _ = stopped.run([stopDir + "/C0002.mov"])
        check(!fm.fileExists(atPath: stopDir + "/Proxy"), "proxies: a stopped job leaves nothing behind")
        func sized(_ w: Int, _ h: Int, _ s: ProxySettings.Size, _ ew: Int, _ eh: Int) -> Bool {
            let o = ProxyMaker.outputSize(width: w, height: h, size: s)
            return o.width == ew && o.height == eh
        }
        check(sized(3840, 2160, .hd1080, 1920, 1080) && sized(1280, 720, .hd1080, 1280, 720)
              && sized(1920, 1080, .quarter, 480, 270) && sized(4096, 2160, .half, 2048, 1080),
              "proxies: frame sizes keep the shape, never enlarge, and stay even")
    }

    /// Exactly one clip listed, C0001.mov (paths may come back with /private in front of the temp folder).
    private static func onlyClip(_ listed: [String]) -> Bool {
        listed.count == 1 && (listed[0] as NSString).lastPathComponent == "C0001.mov"
    }

    // MARK: reading

    /// The first frame number in the movie's timecode track, or nil when it has none.
    static func timecodeFrame(_ asset: AVAsset) -> Int? {
        guard let track = asset.tracks(withMediaType: .timecode).first,
              let desc = (track.formatDescriptions.first as CFTypeRef?).map({ $0 as! CMFormatDescription }),
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(out) else { return nil }
        reader.add(out)
        guard reader.startReading(), let sample = out.copyNextSampleBuffer(),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        defer { reader.cancelReading() }
        if CMFormatDescriptionGetMediaSubType(desc) == CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode64) {
            var v: Int64 = 0
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 8, destination: &v) == kCMBlockBufferNoErr else { return nil }
            return Int(Int64(bigEndian: v))
        }
        var v: Int32 = 0
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: 4, destination: &v) == kCMBlockBufferNoErr else { return nil }
        return Int(Int32(bigEndian: v))
    }

    static func audioChannels(_ asset: AVAsset) -> Int {
        guard let track = asset.tracks(withMediaType: .audio).first,
              let desc = (track.formatDescriptions.first as CFTypeRef?).map({ $0 as! CMAudioFormatDescription }),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee else { return 0 }
        return Int(asbd.mChannelsPerFrame)
    }

    // MARK: making the test clip

    /// Writes the test clip. H.264 first; Motion JPEG if this Mac has no H.264 encoder. Returns the codec used.
    static func makeClip(at path: String) -> String? {
        for (codec, name) in [(AVVideoCodecType.h264, "H.264"), (AVVideoCodecType.proRes422, "ProRes 422"),
                              (AVVideoCodecType.jpeg, "Motion JPEG")] {
            try? FileManager.default.removeItem(atPath: path)
            if write(path, codec: codec) { return name }
            print("INFO  proxies: couldn't write a \(name) test clip (\(lastFailure))")
        }
        return nil
    }

    private static func waitReady(_ input: AVAssetWriterInput) -> Bool {
        var tries = 0
        while !input.isReadyForMoreMediaData {
            if tries > 2000 { return false }      // 10 seconds
            usleep(5000)
            tries += 1
        }
        return true
    }

    private static var lastFailure = ""

    private static func write(_ path: String, codec: AVVideoCodecType) -> Bool {
        var stage = "setup"
        var writerRef: AVAssetWriter?
        defer {
            if FileManager.default.fileExists(atPath: path) == false || writerRef?.status != .completed {
                lastFailure = "at \(stage): \(writerRef?.error.map { "\($0)" } ?? "no writer error")"
            }
        }
        let w = 640, h = 360
        guard let writer = try? AVAssetWriter(outputURL: URL(fileURLWithPath: path), fileType: .mov) else { return false }
        writerRef = writer
        stage = "video settings"
        let vSettings: [String: Any] = [AVVideoCodecKey: codec.rawValue, AVVideoWidthKey: w, AVVideoHeightKey: h]
        guard writer.canApply(outputSettings: vSettings, forMediaType: .video) else { return false }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])

        // Stereo 16-bit 48 kHz PCM, written as it is.
        var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                               mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        var newAudioDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &newAudioDesc) == noErr, let audioDesc = newAudioDesc else { return false }
        let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioDesc)
        aIn.expectsMediaDataInRealTime = false

        // Timecode: one sample holding the first frame number, lasting the whole clip.
        var newTCDesc: CMTimeCodeFormatDescription?
        guard CMTimeCodeFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                timeCodeFormatType: CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode32),
                                                frameDuration: CMTime(value: 1, timescale: fps), frameQuanta: UInt32(fps),
                                                flags: UInt32(kCMTimeCodeFlag_24HourMax), extensions: nil,
                                                formatDescriptionOut: &newTCDesc) == noErr, let tcDesc = newTCDesc else { return false }
        let tIn = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: tcDesc)
        tIn.expectsMediaDataInRealTime = false

        stage = "adding inputs (video \(writer.canAdd(vIn)), audio \(writer.canAdd(aIn)), timecode \(writer.canAdd(tIn)))"
        guard writer.canAdd(vIn), writer.canAdd(aIn), writer.canAdd(tIn) else { return false }
        writer.add(vIn)
        writer.add(aIn)
        writer.add(tIn)
        let kind = AVAssetTrack.AssociationType.timecode.rawValue
        if vIn.canAddTrackAssociation(withTrackOf: tIn, type: kind) { vIn.addTrackAssociation(withTrackOf: tIn, type: kind) }
        stage = "start writing"
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        stage = "timecode sample"
        guard let tcSample = timecodeSample(tcDesc), waitReady(tIn), tIn.append(tcSample) else {
            writer.cancelWriting()
            return false
        }
        tIn.markAsFinished()

        // 0.2-second slices of picture and sound, so the writer can interleave them.
        let perSlice = 5, audioPerSlice = 9_600
        for slice in 0..<(frames / perSlice) {
            stage = "video slice \(slice)"
            for f in (slice * perSlice)..<((slice + 1) * perSlice) {
                guard waitReady(vIn), let pb = picture(f, adaptor: adaptor, w: w, h: h),
                      adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps)) else {
                    writer.cancelWriting()
                    return false
                }
            }
            stage = "audio slice \(slice)"
            guard waitReady(aIn), let s = sound(start: slice * audioPerSlice, count: audioPerSlice, desc: audioDesc),
                  aIn.append(s) else {
                writer.cancelWriting()
                return false
            }
        }
        vIn.markAsFinished()
        aIn.markAsFinished()
        stage = "finishing"
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        return writer.status == .completed
    }

    private static func picture(_ f: Int, adaptor: AVAssetWriterInputPixelBufferAdaptor, w: Int, h: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            _ = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
        }
        if made == nil {
            _ = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &made)
        }
        guard let pb = made else { return nil }
        CVPixelBufferLockBaseAddress(pb, CVPixelBufferLockFlags(rawValue: 0))
        defer { CVPixelBufferUnlockBaseAddress(pb, CVPixelBufferLockFlags(rawValue: 0)) }
        guard let raw = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let base = raw.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<h {
            let line = base + y * row
            for x in 0..<w {
                let p = line + x * 4
                p[0] = UInt8(truncatingIfNeeded: x + f * 8)
                p[1] = UInt8(truncatingIfNeeded: y * 2)
                p[2] = UInt8(truncatingIfNeeded: f * 5)
                p[3] = 255
            }
        }
        return pb
    }

    private static func sound(start: Int, count: Int, desc: CMAudioFormatDescription) -> CMSampleBuffer? {
        var pcm = [Int16](repeating: 0, count: count * 2)
        for i in 0..<count {
            let v = Int16(sin(Double(start + i) * 2 * Double.pi * 440 / 48_000) * 8_000)
            pcm[2 * i] = v
            pcm[2 * i + 1] = v
        }
        let bytes = count * 4
        var newBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: bytes, flags: 0,
                                                 blockBufferOut: &newBlock) == kCMBlockBufferNoErr, let block = newBlock else { return nil }
        let copied = pcm.withUnsafeBytes { buf -> OSStatus in
            guard let p = buf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: p, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: desc, sampleCount: count,
                                                                   presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000),
                                                                   packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    private static func timecodeSample(_ desc: CMTimeCodeFormatDescription) -> CMSampleBuffer? {
        var frame = startFrame.bigEndian
        var newBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: 4, flags: 0,
                                                 blockBufferOut: &newBlock) == kCMBlockBufferNoErr, let block = newBlock else { return nil }
        let copied = withUnsafeBytes(of: &frame) { buf -> OSStatus in
            guard let p = buf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: p, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: CMTimeValue(frames), timescale: fps),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: desc, sampleCount: 1,
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
