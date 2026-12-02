import AVFoundation
import CoreMedia
import CoreVideo
import Foundation

// Self-test only: writes small QuickTime movies with picture, optional stereo sound and an optional
// timecode track. Every input is fed from one loop that only appends to inputs that are ready, so the
// writer's interleaving can never leave us waiting on one track while it waits on another.

enum TestClip {
    enum Timecode { case none, single, perSecond }

    struct Result {
        var ok: Bool
        var note: String
    }

    static func write(_ path: String, codec: AVVideoCodecType = .h264, width w: Int = 160, height h: Int = 90,
                      fps: Int32 = 25, frames: Int = 50, startFrame: Int32 = 90_000,
                      audio: Bool = true, timecode: Timecode = .single) -> Result {
        try? FileManager.default.removeItem(atPath: path)
        let url = URL(fileURLWithPath: path)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return Result(ok: false, note: "no writer") }
        let vSettings: [String: Any] = [AVVideoCodecKey: codec.rawValue, AVVideoWidthKey: w, AVVideoHeightKey: h]
        guard writer.canApply(outputSettings: vSettings, forMediaType: .video) else {
            return Result(ok: false, note: "\(codec.rawValue) can't be written here")
        }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: vSettings)
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(vIn) else { return Result(ok: false, note: "can't add video") }
        writer.add(vIn)

        // Sound: stereo 16-bit 48 kHz PCM, written as it is.
        var aIn: AVAssetWriterInput?
        var audioDesc: CMAudioFormatDescription?
        if audio {
            var asbd = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                   mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                                   mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                   mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
            var d: CMAudioFormatDescription?
            if CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                              magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                              formatDescriptionOut: &d) == noErr, let d {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: d)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    aIn = input
                    audioDesc = d
                }
            }
            if aIn == nil { return Result(ok: false, note: "can't add sound") }
        }

        // Timecode.
        var tIn: AVAssetWriterInput?
        var tcDesc: CMTimeCodeFormatDescription?
        if timecode != .none {
            var d: CMTimeCodeFormatDescription?
            if CMTimeCodeFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                 timeCodeFormatType: CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode32),
                                                 frameDuration: CMTime(value: 1, timescale: fps), frameQuanta: UInt32(fps),
                                                 flags: UInt32(kCMTimeCodeFlag_24HourMax), extensions: nil,
                                                 formatDescriptionOut: &d) == noErr, let d {
                let input = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: d)
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) {
                    writer.add(input)
                    let kind = AVAssetTrack.AssociationType.timecode.rawValue
                    if vIn.canAddTrackAssociation(withTrackOf: input, type: kind) {
                        vIn.addTrackAssociation(withTrackOf: input, type: kind)
                    }
                    tIn = input
                    tcDesc = d
                }
            }
            if tIn == nil { return Result(ok: false, note: "can't add timecode") }
        }

        guard writer.startWriting() else {
            return Result(ok: false, note: "start: \(writer.error.map { "\($0)" } ?? "?")")
        }
        writer.startSession(atSourceTime: .zero)

        // What goes in, in time order per track.
        let audioPerSlice = 9_600                                   // 0.2 s
        let audioTotal = Int(Int64(frames) * 48_000 / Int64(fps))
        let tcSamples: [(start: Int, count: Int)] = {
            switch timecode {
            case .none: return []
            case .single: return [(0, frames)]
            case .perSecond:
                return stride(from: 0, to: frames, by: Int(fps)).map { ($0, min(Int(fps), frames - $0)) }
            }
        }()

        var vNext = 0, aNext = 0, tNext = 0
        var vDone = false, aDone = aIn == nil, tDone = tIn == nil
        var idle = 0
        while !(vDone && aDone && tDone) {
            if writer.status == .failed {
                return Result(ok: false, note: "failed: \(writer.error.map { "\($0)" } ?? "?")")
            }
            var moved = false
            if !tDone, let tIn, let tcDesc, tIn.isReadyForMoreMediaData {
                let s = tcSamples[tNext]
                guard let sample = timecodeSample(frame: startFrame + Int32(s.start), at: s.start, count: s.count,
                                                  fps: fps, desc: tcDesc), tIn.append(sample) else {
                    return Result(ok: false, note: "timecode append: \(writer.error.map { "\($0)" } ?? "?")")
                }
                tNext += 1
                if tNext == tcSamples.count { tIn.markAsFinished(); tDone = true }
                moved = true
            }
            if !vDone, vIn.isReadyForMoreMediaData {
                guard let pb = picture(vNext, adaptor: adaptor, w: w, h: h),
                      adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(vNext), timescale: fps)) else {
                    return Result(ok: false, note: "video append \(vNext): \(writer.error.map { "\($0)" } ?? "?")")
                }
                vNext += 1
                if vNext == frames { vIn.markAsFinished(); vDone = true }
                moved = true
            }
            if !aDone, let aIn, let audioDesc, aIn.isReadyForMoreMediaData {
                let count = min(audioPerSlice, audioTotal - aNext)
                guard let s = sound(start: aNext, count: count, desc: audioDesc), aIn.append(s) else {
                    return Result(ok: false, note: "audio append: \(writer.error.map { "\($0)" } ?? "?")")
                }
                aNext += count
                if aNext >= audioTotal { aIn.markAsFinished(); aDone = true }
                moved = true
            }
            if moved {
                idle = 0
            } else {
                idle += 1
                if idle > 4000 {    // ~8 s with nothing ready
                    writer.cancelWriting()
                    return Result(ok: false, note: "stalled at video \(vNext)/\(frames), audio \(aNext)/\(audioTotal), "
                                  + "timecode \(tNext)/\(tcSamples.count); ready: video \(vIn.isReadyForMoreMediaData), "
                                  + "audio \(aIn?.isReadyForMoreMediaData ?? false), timecode \(tIn?.isReadyForMoreMediaData ?? false)")
                }
                usleep(2000)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: fps))
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 30) == .success else { return Result(ok: false, note: "finish timed out") }
        guard writer.status == .completed else {
            return Result(ok: false, note: "finish: \(writer.error.map { "\($0)" } ?? "?")")
        }
        return Result(ok: true, note: "written")
    }

    /// Tracks and start timecode of a movie, for INFO lines.
    static func describe(_ path: String) -> String {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let v = asset.tracks(withMediaType: .video).count
        let a = asset.tracks(withMediaType: .audio).count
        let t = asset.tracks(withMediaType: .timecode).count
        var why = ""
        let tc = TimecodeRead.start(asset, why: &why).map { "frame \($0.frame) at \($0.quanta) fps" } ?? "none: \(why)"
        return "video \(v), audio \(a), timecode tracks \(t), start \(tc), \(String(format: "%.2f", asset.duration.seconds)) s"
    }

    private static func picture(_ f: Int, adaptor: AVAssetWriterInputPixelBufferAdaptor, w: Int, h: Int) -> CVPixelBuffer? {
        var made: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool { _ = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) }
        if made == nil { _ = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &made) }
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
                                                 blockBufferOut: &newBlock) == kCMBlockBufferNoErr, let block = newBlock,
              CMBlockBufferAssureBlockMemory(block) == kCMBlockBufferNoErr else { return nil }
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

    private static func timecodeSample(frame: Int32, at start: Int, count: Int, fps: Int32,
                                       desc: CMTimeCodeFormatDescription) -> CMSampleBuffer? {
        var value = frame.bigEndian
        var newBlock: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: 4, flags: 0,
                                                 blockBufferOut: &newBlock) == kCMBlockBufferNoErr, let block = newBlock,
              CMBlockBufferAssureBlockMemory(block) == kCMBlockBufferNoErr else { return nil }
        let copied = withUnsafeBytes(of: &value) { buf -> OSStatus in
            guard let p = buf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: p, blockBuffer: block, offsetIntoDestination: 0, dataLength: 4)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: CMTimeValue(count), timescale: fps),
                                        presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: fps),
                                        decodeTimeStamp: .invalid)
        var size = 4
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: desc, sampleCount: 1,
                                   sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
