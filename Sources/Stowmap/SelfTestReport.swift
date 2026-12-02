import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import PDFKit

// Self-test for the offload report: copies a small "card" (a couple of plain files and, where this Mac
// can write one, a short H.264 movie with a timecode track), builds the report and opens it with PDFKit.
// Part of `Stowmap --selftest`.

enum ReportTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let card = base + "/report/A001"
        let dest = base + "/report/dest"
        try? fm.createDirectory(atPath: card + "/CLIPS", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: dest, withIntermediateDirectories: true)
        fm.createFile(atPath: card + "/notes.txt", contents: Data("Day 1, camera A\n".utf8))
        fm.createFile(atPath: card + "/CLIPS/A001C002.braw", contents: Data(repeating: 7, count: 4096))

        // Timecode arithmetic, including drop frame.
        check(OffloadReport.timecode(frame: 86_400, quanta: 24, dropFrame: false) == "01:00:00:00", "report: 24 fps timecode")
        check(OffloadReport.timecode(frame: 107_892, quanta: 30, dropFrame: true) == "01:00:00;00", "report: 29.97 drop-frame timecode")
        check(OffloadReport.timecode(frame: 1_800, quanta: 30, dropFrame: true) == "00:01:00;02", "report: drop frame skips 00 and 01 each minute")

        let movie = card + "/CLIPS/A001C001.mov"
        let madeMovie = makeMovie(movie, frames: 12, startFrame: 86_400)
        if !madeMovie { print("INFO  couldn't write a test movie on this Mac; the report is tested with plain files") }

        if madeMovie {
            let clip = OffloadReport.Clip(rel: "A001C001.mov", size: 1, hash: "", kind: .video, container: "MOV")
            let read = OffloadReport.analyze(clip, path: movie, thumbnail: true)
            check(read.readable && read.codec == "H.264" && read.width == 160 && read.height == 90,
                  "report: reads the codec and frame size of a movie (\(read.codec ?? "none") \(read.width)×\(read.height))")
            check(abs((read.fps ?? 0) - 24) < 0.1 && abs((read.duration ?? 0) - 0.5) < 0.1,
                  "report: reads frame rate and duration (\(read.fps ?? 0) fps, \(read.duration ?? 0) s)")
            check(read.timecode == "01:00:00:00", "report: reads the start timecode from the timecode track (\(read.timecode ?? "none"))")
            check(read.thumb != nil, "report: makes a thumbnail of the movie")
        }
        let braw = OffloadReport.analyze(OffloadReport.Clip(rel: "A001C002.braw", size: 4096, hash: "", kind: .video, container: "BRAW"),
                                         path: card + "/CLIPS/A001C002.braw", thumbnail: true)
        check(!braw.readable && braw.thumb == nil, "report: camera raw that macOS can't read is listed, not opened")

        // A real copy, then the report from it.
        var o = TransferOptions(hash: .xxh64, verify: .destination, conflict: .skip)
        o.report = true
        let plan = TransferPlanner.build(sources: [card], options: o)
        let engine = TransferEngine(plan: plan, destinations: [dest], options: o)
        engine.run()
        let snap = engine.snapshot()
        check(snap.problems.isEmpty, "report: the copy for the report verifies")
        let input = OffloadReport.Input(sources: [card], destinations: [dest], destNames: ["dest"], options: o,
                                        snapshot: snap, rows: engine.manifestRows)
        let paths = OffloadReport.make(input)
        let first = paths.first ?? ""
        check(paths.count == 1 && fm.fileExists(atPath: first) && (first as NSString).lastPathComponent.hasPrefix("A001 – Offload Report "),
              "report: a PDF named after the card is written in the destination (\((first as NSString).lastPathComponent))")
        let leftovers = (try? fm.contentsOfDirectory(atPath: dest))?.filter { $0.hasSuffix(".stowmap-partial") } ?? []
        check(leftovers.isEmpty, "report: no temporary file is left behind")

        let doc = first.isEmpty ? nil : PDFDocument(url: URL(fileURLWithPath: first))
        check((doc?.pageCount ?? 0) >= 1, "report: opens in PDFKit with at least one page (\(doc?.pageCount ?? 0))")
        let text = doc?.string ?? ""
        check(text.contains("Offload report") && text.contains("A001") && text.contains("verified"),
              "report: page 1 has the title, the card and the verified status")
        if madeMovie {
            check(text.contains("A001C001.mov") && text.contains("H.264") && text.contains("01:00:00:00"),
                  "report: the clip table lists the movie with its codec and timecode")
        }

        // A second report never replaces the first.
        let again = OffloadReport.make(input)
        check(again.count == 1 && again.first != first && fm.fileExists(atPath: first),
              "report: a second report gets its own name and the first is kept")

        // Many clips: page 1 stays a summary and the list continues on later pages.
        var many = input
        var rows: [(rel: String, size: Int64, hash: String, modified: Date)] = []
        for i in 0..<150 { rows.append((rel: String(format: "A001/CLIPS/A001C%03d.braw", i + 10), size: 1_000_000, hash: "0123456789abcdef", modified: Date())) }
        many.rows = [rows]
        many.destinations = [base + "/report/many"]
        try? fm.createDirectory(atPath: base + "/report/many", withIntermediateDirectories: true)
        let long = OffloadReport.make(many)
        let longDoc = long.first.flatMap { PDFDocument(url: URL(fileURLWithPath: $0)) }
        check((longDoc?.pageCount ?? 0) >= 2, "report: a long clip list continues on a second page (\(longDoc?.pageCount ?? 0) pages)")
    }

    /// A short H.264 QuickTime movie (160×90, 24 fps) with a timecode track starting at `startFrame`.
    static func makeMovie(_ path: String, frames: Int, startFrame: Int32) -> Bool {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return false }
        let w = 160, h = 90
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
        ])
        video.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
        ])
        guard writer.canAdd(video) else { return false }
        writer.add(video)

        // Timecode track: one sample holding the starting frame number, big-endian.
        var desc: CMTimeCodeFormatDescription?
        let made = CMTimeCodeFormatDescriptionCreate(allocator: kCFAllocatorDefault,
                                                     timeCodeFormatType: CMTimeCodeFormatType(kCMTimeCodeFormatType_TimeCode32),
                                                     frameDuration: CMTime(value: 1, timescale: 24), frameQuanta: 24,
                                                     flags: 0, extensions: nil, formatDescriptionOut: &desc)
        var timecodeInput: AVAssetWriterInput?
        if made == 0, let format = desc {
            let tc = AVAssetWriterInput(mediaType: .timecode, outputSettings: nil, sourceFormatHint: format)
            tc.expectsMediaDataInRealTime = false
            if writer.canAdd(tc) {
                writer.add(tc)
                video.addTrackAssociation(withTrackOf: tc, type: AVAssetTrack.AssociationType.timecode.rawValue)
                timecodeInput = tc
            }
        }

        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        func waitFor(_ input: AVAssetWriterInput) -> Bool {
            var spins = 0
            while !input.isReadyForMoreMediaData {
                usleep(2000)
                spins += 1
                if spins > 2500 || writer.status == .failed { return false }
            }
            return true
        }

        // The timecode sample goes first so the writer never waits on it while frames are appended.
        if let tc = timecodeInput, let format = desc {
            var bigEndian = startFrame.bigEndian
            var block: CMBlockBuffer?
            var sample: CMSampleBuffer?
            if CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4,
                                                  blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                  offsetToData: 0, dataLength: 4, flags: 0, blockBufferOut: &block) == 0,
               let bb = block, CMBlockBufferAssureBlockMemory(bb) == 0,
               CMBlockBufferReplaceDataBytes(with: &bigEndian, blockBuffer: bb, offsetIntoDestination: 0, dataLength: 4) == 0 {
                var timing = CMSampleTimingInfo(duration: CMTime(value: CMTimeValue(frames), timescale: 24),
                                                presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
                var size = 4
                if CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: bb, dataReady: true,
                                        makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == 0,
                   let sb = sample, waitFor(tc) {
                    _ = tc.append(sb)
                }
            }
            tc.markAsFinished()
        }

        for i in 0..<frames {
            var pixels: CVPixelBuffer?
            _ = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, nil, &pixels)
            guard let buffer = pixels else { return false }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let row = CVPixelBufferGetBytesPerRow(buffer)
                let p = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<h {
                    for x in 0..<w {
                        let o = y * row + x * 4
                        p[o] = UInt8(x * 255 / w)
                        p[o + 1] = UInt8(y * 255 / h)
                        p[o + 2] = UInt8((i * 20) & 0xff)
                        p[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            guard waitFor(video), adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 24)) else {
                return false
            }
        }
        video.markAsFinished()

        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        guard done.wait(timeout: .now() + 20) == .success else { return false }
        return writer.status == .completed
    }
}
