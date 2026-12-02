import AVFoundation
import CoreMedia
import Foundation

/// Reads the start of a movie's timecode track (tmcd / tc64): the first frame number, the frames per
/// second it counts in, and whether it's drop frame. Tries AVAssetReader first, then reads the first
/// sample's bytes straight from the file via a sample cursor. `why` says which step failed.
enum TimecodeRead {
    struct Start {
        let frame: Int64
        let quanta: Int
        let dropFrame: Bool
    }

    static func start(_ asset: AVAsset) -> Start? {
        var why = ""
        return start(asset, why: &why)
    }

    static func start(_ asset: AVAsset, why: inout String) -> Start? {
        guard let track = asset.tracks(withMediaType: .timecode).first else { why = "no timecode track"; return nil }
        guard let first = track.formatDescriptions.first else { why = "timecode track has no format"; return nil }
        let fd = first as! CMFormatDescription
        let sub = CMFormatDescriptionGetMediaSubType(fd)
        let is64 = sub == CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode64)
        guard is64 || sub == CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode32) else {
            why = "timecode format \(sub) isn't tmcd or tc64"
            return nil
        }
        let quanta = Int(CMTimeCodeFormatDescriptionGetFrameQuanta(fd))
        let drop = CMTimeCodeFormatDescriptionGetTimeCodeFlags(fd) & UInt32(kCMTimeCodeFlag_DropFrame) != 0
        guard quanta > 0 else { why = "timecode counts 0 frames a second"; return nil }
        let size = is64 ? 8 : 4

        var steps: [String] = []
        if let bytes = viaReader(asset, track, size: size, steps: &steps) ?? viaCursor(track, size: size, steps: &steps) {
            var v: Int64 = 0
            for b in bytes { v = (v << 8) | Int64(b) }        // big-endian
            if !is64 { v = Int64(Int32(truncatingIfNeeded: v)) }
            guard v >= 0 else { why = "negative frame number"; return nil }
            return Start(frame: v, quanta: quanta, dropFrame: drop)
        }
        why = steps.joined(separator: "; ")
        return nil
    }

    private static func viaReader(_ asset: AVAsset, _ track: AVAssetTrack, size: Int, steps: inout [String]) -> [UInt8]? {
        guard let reader = try? AVAssetReader(asset: asset) else { steps.append("reader: couldn't open"); return nil }
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        guard reader.canAdd(out) else { steps.append("reader: can't add the timecode track"); return nil }
        reader.add(out)
        guard reader.startReading() else {
            steps.append("reader: \(reader.error?.localizedDescription ?? "didn't start")")
            return nil
        }
        defer { reader.cancelReading() }
        guard let sample = out.copyNextSampleBuffer() else {
            steps.append("reader: no sample (\(reader.status.rawValue), \(reader.error?.localizedDescription ?? "no error"))")
            return nil
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { steps.append("reader: sample has no data"); return nil }
        guard CMBlockBufferGetDataLength(block) >= size else {
            steps.append("reader: sample is \(CMBlockBufferGetDataLength(block)) bytes")
            return nil
        }
        var bytes = [UInt8](repeating: 0, count: size)
        let status = bytes.withUnsafeMutableBytes { buf -> OSStatus in
            guard let p = buf.baseAddress else { return -1 }
            return CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: p)
        }
        guard status == kCMBlockBufferNoErr else { steps.append("reader: copy failed \(status)"); return nil }
        return bytes
    }

    private static func viaCursor(_ track: AVAssetTrack, size: Int, steps: inout [String]) -> [UInt8]? {
        guard track.canProvideSampleCursors, let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else {
            steps.append("cursor: not available")
            return nil
        }
        let range = cursor.currentSampleStorageRange
        guard let url = cursor.currentChunkStorageURL, range.length >= Int64(size), range.offset >= 0 else {
            steps.append("cursor: no storage for the first sample")
            return nil
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { steps.append("cursor: couldn't open the file"); return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(range.offset))
            guard let data = try handle.read(upToCount: size), data.count == size else {
                steps.append("cursor: short read")
                return nil
            }
            return [UInt8](data)
        } catch {
            steps.append("cursor: \(error.localizedDescription)")
            return nil
        }
    }
}
