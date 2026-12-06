import Foundation
import AVFoundation
import CoreMedia
import CoreGraphics

// Self-test for dailies (Dailies.swift): a 2-second 640x360 clip with timecode 01:00:00:00 and stereo sound
// becomes <out>/C0001.mp4: H.264, the same length, sound kept, never wider than 1920, the burn-in visible
// where it should be; a second run never overwrites; a stop leaves nothing; camera raw is skipped.

enum DailiesTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = base + "/dailies/A001", out = base + "/dailies/out"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let clip = dir + "/C0001.mov"
        let fps = ProxyTests.fps
        let written = TestClip.write(clip, codec: .h264, width: 640, height: 360, fps: fps, frames: ProxyTests.frames,
                                     startFrame: ProxyTests.startFrame, audio: true, timecode: .single)
        if !written.ok || TimecodeRead.start(AVURLAsset(url: URL(fileURLWithPath: clip))) == nil {
            guard ProxyTests.makeClip(at: clip) != nil else {
                check(false, "dailies: made a test clip with timecode and stereo sound")
                return
            }
        }
        check(OffloadReport.timecode(frame: Int64(ProxyTests.startFrame), quanta: Int(fps), dropFrame: false) == "01:00:00:00",
              "dailies: the burn-in timecode for the first frame reads 01:00:00:00")

        var s = DailiesSettings()
        s.text = "For review"
        s.burnDate = true
        let listed = DailiesMaker.clips(under: [dir], folder: out, keepGoing: { true })
        check(listed.count == 1 && (listed.first.map { ($0 as NSString).lastPathComponent } == "C0001.mov"),
              "dailies: the listing finds the one clip")
        let results = DailiesMaker(settings: s, folder: out).run(listed)
        guard let r = results.first, r.outcome == .made, let path = r.output else {
            let note = results.first?.note ?? "no result"
            let leftovers = ((try? fm.contentsOfDirectory(atPath: out)) ?? []).filter { $0.hasSuffix(ProxyMaker.partialSuffix) }
            check(leftovers.isEmpty, "dailies: a failed daily leaves no partial file")
            if note.hasPrefix("This Mac can't write H.264") {
                print("INFO  dailies: no H.264 encoder on this Mac: \(note)")
            } else {
                check(false, "dailies: C0001.mp4 made (\(note))")
            }
            return
        }
        check((path as NSString).lastPathComponent == "C0001.mp4" && fm.fileExists(atPath: path), "dailies: written as C0001.mp4")
        let source = AVURLAsset(url: URL(fileURLWithPath: clip))
        let daily = AVURLAsset(url: URL(fileURLWithPath: path))
        let vTrack = daily.tracks(withMediaType: .video).first
        let codec = vTrack.flatMap { ($0.formatDescriptions.first as CFTypeRef?).map { CMFormatDescriptionGetMediaSubType($0 as! CMFormatDescription) } }
        check(codec == kCMVideoCodecType_H264, "dailies: the picture is H.264")
        let frame = 1.0 / Double(fps)
        let durOK = abs(daily.duration.seconds - source.duration.seconds) <= frame + 0.0001
        check(durOK, "dailies: as long as the clip (\(daily.duration.seconds)s vs \(source.duration.seconds)s)")
        let size = vTrack?.naturalSize ?? .zero
        check(Int(size.width) == 640 && Int(size.height) == 360 && Int(size.width) <= DailiesMaker.maxWidth,
              "dailies: 640x360 kept, never enlarged (\(Int(size.width))x\(Int(size.height)))")
        let rate = vTrack?.nominalFrameRate ?? 0
        check(abs(Double(rate) - Double(fps)) < 0.05, "dailies: keeps 25 fps (\(rate))")
        if r.note.contains("couldn't encode AAC") {
            print("INFO  dailies: no AAC encoder on this Mac; the daily has no sound")
        } else {
            let channels = ProxyTests.audioChannels(daily)
            check(channels == 2, "dailies: stereo sound (\(channels) channels)")
        }

        // The burn-in: the top-left corner (clip name) differs from the source much more than the middle does.
        if let a = frameBytes(source, at: 1.0, width: 640, height: 360), let b = frameBytes(daily, at: 1.0, width: 640, height: 360) {
            let corner = meanDifference(a, b, width: 640, x: 14..<46, y: 13..<28)
            let middle = meanDifference(a, b, width: 640, x: 280..<360, y: 160..<200)
            check(corner > 20 && corner > middle + 12,
                  "dailies: the clip name is burned in top left (difference \(Int(corner)) there, \(Int(middle)) in the middle)")
            let tc = meanDifference(a, b, width: 640, x: 560..<620, y: 333..<347)
            check(tc > 20, "dailies: the timecode is burned in bottom right (difference \(Int(tc)))")
        } else {
            check(false, "dailies: frames of the clip and the daily can be read back")
        }

        // Again: the first daily is left alone and the new one is "C0001 2.mp4".
        let firstSize = (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64
        let again = DailiesMaker(settings: s, folder: out).run(listed)
        check(again.first?.output.map { ($0 as NSString).lastPathComponent } == "C0001 2.mp4"
              && (try? fm.attributesOfItem(atPath: path))?[.size] as? Int64 == firstSize,
              "dailies: a second run never overwrites (\(again.first?.output.map { ($0 as NSString).lastPathComponent } ?? again.first?.note ?? "nothing"))")

        // Several at once: three clips with the same name (from three cards) each get their own daily.
        let multiOut = base + "/dailies/multi"
        var same: [String] = []
        for card in ["B001", "C001", "D001"] {
            let d = base + "/dailies/" + card
            try? fm.createDirectory(atPath: d, withIntermediateDirectories: true)
            try? fm.copyItem(atPath: clip, toPath: d + "/C0001.mov")
            same.append(d + "/C0001.mov")
        }
        let multi = DailiesMaker(settings: s, folder: multiOut).run(same)
        let names = Set(multi.compactMap { $0.output.map { ($0 as NSString).lastPathComponent } })
        check(multi.count == 3 && multi.allSatisfy { $0.outcome == .made } && names.count == 3
              && multi.allSatisfy { $0.output.map { fm.fileExists(atPath: $0) } ?? false },
              "dailies: three clips at once with the same name all get their own daily (\(names.sorted().joined(separator: ", ")))")

        // A stop before starting makes nothing; camera raw is skipped with a note.
        let stopOut = base + "/dailies/stopped"
        let stopped = DailiesMaker(settings: s, folder: stopOut)
        stopped.cancel()
        _ = stopped.run(listed)
        check(!fm.fileExists(atPath: stopOut), "dailies: a stopped job leaves nothing behind")
        let rawDir = base + "/dailies/R001"
        try? fm.createDirectory(atPath: rawDir, withIntermediateDirectories: true)
        fm.createFile(atPath: rawDir + "/A001_C001.braw", contents: Data(repeating: 0, count: 64))
        let raw = DailiesMaker(settings: s, folder: base + "/dailies/raw").run(DailiesMaker.clips(under: [rawDir], folder: out, keepGoing: { true }))
        check(raw.count == 1 && raw.first?.outcome == .native, "dailies: camera raw is skipped with a note")
        let leftovers = ((try? fm.contentsOfDirectory(atPath: out)) ?? []).filter { $0.hasSuffix(ProxyMaker.partialSuffix) }
        check(leftovers.isEmpty, "dailies: no partial files left in the output folder")

        func sized(_ w: Int, _ h: Int, _ ew: Int, _ eh: Int) -> Bool {
            let o = DailiesMaker.outputSize(width: w, height: h)
            return o.width == ew && o.height == eh
        }
        check(sized(3840, 2160, 1920, 1080) && sized(1280, 720, 1280, 720) && sized(4096, 2160, 1920, 1012) && sized(1080, 1920, 1080, 1920),
              "dailies: frame sizes are at most 1920 wide, keep the shape and stay even")
        check(DailiesMaker.orientation(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)) == .right
              && DailiesMaker.orientation(.identity) == .up, "dailies: phone clips are turned upright")
        var cloud = DailiesSettings()
        cloud.base = NSHomeDirectory() + "/Library/CloudStorage/GoogleDrive-someone/My Drive/Stowmap Dailies"
        check(CloudFolders.service(for: cloud.basePath) == "Google Drive" && cloud.cloudNote != nil,
              "dailies: a Google Drive folder is recognised as synced")
    }

    /// One frame as 8-bit RGBA rows (top row first).
    static func frameBytes(_ asset: AVAsset, at seconds: Double, width: Int, height: Int) -> [UInt8]? {
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        guard let img = try? gen.copyCGImage(at: CMTime(seconds: seconds, preferredTimescale: 600), actualTime: nil) else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let ok = bytes.withUnsafeMutableBytes { buf -> Bool in
            guard let ctx = CGContext(data: buf.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? bytes : nil
    }

    /// Mean absolute difference (0–255) of the RGB values in a box, rows counted from the top.
    static func meanDifference(_ a: [UInt8], _ b: [UInt8], width: Int, x: Range<Int>, y: Range<Int>) -> Double {
        var sum = 0, n = 0
        for row in y {
            for col in x {
                let i = (row * width + col) * 4
                for k in 0..<3 { sum += abs(Int(a[i + k]) - Int(b[i + k])); n += 1 }
            }
        }
        return n == 0 ? 0 : Double(sum) / Double(n)
    }
}
