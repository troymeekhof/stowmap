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
        for tc in [TestClip.Timecode.single, .perSecond] {
            let r = TestClip.write(path, codec: .h264, width: 160, height: 90, fps: 24, frames: frames,
                                   startFrame: startFrame, audio: false, timecode: tc)
            print("INFO  report: test movie with \(tc) timecode: \(r.note)" + (r.ok ? " (\(TestClip.describe(path)))" : ""))
            if r.ok && OffloadReport.startTimecodeForTest(path) != nil { return true }
        }
        return FileManager.default.fileExists(atPath: path)
    }
}
