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
        var good: ProxySettings.Codec?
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
            good = c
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
        // Several clips in one folder rendered at the same time: each gets its proxy, the shared Proxy
        // folder is made once, and nothing half-written is left.
        if let c = good {
            let parDir = base + "/proxies/P001"
            try? fm.createDirectory(atPath: parDir, withIntermediateDirectories: true)
            for n in 1...4 { try? fm.copyItem(atPath: clipA, toPath: parDir + "/C000\(n).mov") }
            var s = ProxySettings()
            s.enabled = true
            s.size = .quarter
            s.codec = c
            let maker = ProxyMaker(settings: s)
            maker.lanesOverride = 3
            let results = maker.run(ProxyMaker.clips(under: [parDir], keepGoing: { true }))
            let made = results.filter { $0.outcome == .made }.count
            let inFolder = ((try? fm.contentsOfDirectory(atPath: parDir + "/Proxy")) ?? []).filter { !$0.hasPrefix(".") }
            let partials = inFolder.filter { $0.hasSuffix(ProxyMaker.partialSuffix) }
            check(results.count == 4 && made == 4 && inFolder.count == 4 && partials.isEmpty,
                  "proxies: three clips at once in one folder all get their proxy (\(made) of 4 made, \(inFolder.count) files)")
            if made != 4 { for r in results where r.outcome != .made { print("      \((r.clip as NSString).lastPathComponent): \(r.note)") } }
        }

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
        TimecodeRead.start(asset).map { Int($0.frame) }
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
        // What this Mac can write, for the log (the proxy checks below need only one that works).
        let probe = (path as NSString).deletingLastPathComponent + "/probe.mov"
        for (audio, tc) in [(false, TestClip.Timecode.none), (true, .none), (false, .single), (true, .single), (true, .perSecond)] {
            let r = TestClip.write(probe, audio: audio, timecode: tc)
            print("INFO  proxies: probe sound \(audio), timecode \(tc): \(r.note)" + (r.ok ? " (\(TestClip.describe(probe)))" : ""))
        }
        try? FileManager.default.removeItem(atPath: probe)

        for (codec, name) in [(AVVideoCodecType.h264, "H.264"), (AVVideoCodecType.proRes422, "ProRes 422"),
                              (AVVideoCodecType.jpeg, "Motion JPEG")] {
            for tc in [TestClip.Timecode.single, .perSecond] {
                let r = TestClip.write(path, codec: codec, width: 640, height: 360, fps: fps, frames: frames,
                                       startFrame: startFrame, audio: true, timecode: tc)
                if r.ok && OffloadReport.startTimecodeForTest(path) != nil { return name }
                print("INFO  proxies: \(name) test clip with \(tc) timecode: \(r.note)" + (r.ok ? " (\(TestClip.describe(path)))" : ""))
            }
        }
        return nil
    }
}
