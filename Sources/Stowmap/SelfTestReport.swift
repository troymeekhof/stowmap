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
        colorTests(check: check)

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

    /// Colour naming, Sony sidecar parsing, codec boxes and raw labelling: pure functions, no media needed.
    static func colorTests(check: (Bool, String) -> Void) {
        typealias CI = OffloadReport.ColorInfo

        // CoreMedia format description values.
        let sdr = CI.describe(primaries: "ITU_R_709_2", transfer: "ITU_R_709_2", matrix: "ITU_R_709_2")
        check(sdr.label == "Rec.709" && sdr.matrixNote == nil && !sdr.isLog && !sdr.isHDR,
              "colour: Rec.709 tags read as Rec.709 (\(sdr.label ?? "none"))")
        let hlg = CI.describe(primaries: "ITU_R_2020", transfer: "ITU_R_2100_HLG", matrix: "ITU_R_2020", fullRange: false)
        check(hlg.label == "HLG / Rec.2020" && hlg.isHDR && hlg.matrixNote == nil && hlg.fullRange == false,
              "colour: HLG with Rec.2020 primaries (\(hlg.label ?? "none"))")
        let pq = CI.describe(primaries: "ITU_R_2020", transfer: "SMPTE_ST_2084_PQ", matrix: "ITU_R_2020")
        check(pq.label == "PQ / Rec.2020" && pq.isHDR, "colour: PQ (\(pq.label ?? "none"))")
        let p3 = CI.describe(primaries: "P3_D65", transfer: "IEC_sRGB", matrix: "ITU_R_709_2")
        check(p3.label == "sRGB / P3" && p3.matrixNote == nil, "colour: Display P3 (\(p3.label ?? "none"))")
        let srgb = CI.describe(primaries: "ITU_R_709_2", transfer: "IEC_sRGB", matrix: nil)
        check(srgb.label == "sRGB", "colour: sRGB with Rec.709 primaries is just sRGB (\(srgb.label ?? "none"))")
        let gamma = CI.describe(primaries: "ITU_R_709_2", transfer: "UseGamma", matrix: nil, gammaLevel: 2.2)
        check(gamma.transfer == "Gamma 2.2", "colour: a plain gamma level (\(gamma.transfer ?? "none"))")
        check(CI.describe(primaries: nil, transfer: "Linear", matrix: nil).label == "Linear", "colour: linear transfer")
        let apple = CI.describe(primaries: "ITU_R_2020", transfer: "AppleLog", matrix: "ITU_R_2020")
        check(apple.label == "Apple Log / Rec.2020" && apple.isLog, "colour: Apple Log (\(apple.label ?? "none"))")
        let ntsc = CI.describe(primaries: "SMPTE_C", transfer: "ITU_R_709_2", matrix: "ITU_R_601_4")
        check(ntsc.primaries == "Rec.601" && ntsc.matrixNote == nil, "colour: SMPTE C is Rec.601 with its usual matrix")
        let odd = CI.describe(primaries: "ITU_R_709_2", transfer: "ITU_R_709_2", matrix: "ITU_R_601_4")
        check(odd.matrixNote == "Rec.601 matrix", "colour: a Rec.601 matrix on Rec.709 primaries is pointed out")
        let unknown = CI.describe(primaries: "P22", transfer: "Something", matrix: nil)
        check(unknown.isEmpty && unknown.label == nil, "colour: unknown tags say nothing")

        // Camera log and gamut names, as cameras write them.
        let logs: [(String, String)] = [("s-log3-cine", "S-Log3"), ("S-Log2", "S-Log2"), ("Canon Log 3", "C-Log3"),
                                        ("C-Log2", "C-Log2"), ("V-Log", "V-Log"), ("N-Log", "N-Log"), ("F-Log2", "F-Log2"),
                                        ("F-Log", "F-Log"), ("LogC4", "LogC4"), ("Log C3", "LogC3"), ("D-Log M", "D-Log M"),
                                        ("D-Log", "D-Log"), ("Blackmagic Design Film", "BMD Film"),
                                        ("Blackmagic Film Gen 5", "BMD Film Gen5"), ("Log3G10", "RED Log3G10")]
        for (raw, want) in logs {
            let got = CI.transferName(raw)
            check(got == want && CI(transfer: got).isLog, "colour: \"\(raw)\" is \(want) (\(got ?? "none"))")
        }
        check(CI.transferName("LogCurve") == nil && CI.transferName("rec709") == "Rec.709" && CI.transferName("hlg2") == "HLG",
              "colour: no log is read into an unrelated word; standard names still work")
        check(CI.transferName("s-cinetone") == "S-Cinetone" && !CI(transfer: "S-Cinetone").isLog, "colour: S-Cinetone is a look, not log")
        let gamuts: [(String, String)] = [("S-Gamut3Cine", "S-Gamut3.Cine"), ("s-gamut3", "S-Gamut3"), ("V-Gamut", "V-Gamut"),
                                          ("Cinema Gamut", "Cinema Gamut"), ("ARRI Wide Gamut 4", "ARRI Wide Gamut 4"),
                                          ("AWG3", "ARRI Wide Gamut 3"), ("Blackmagic Wide Gamut", "Blackmagic Wide Gamut"),
                                          ("REDWideGamutRGB", "REDWideGamutRGB"), ("D-Gamut", "D-Gamut"), ("rec2020", "Rec.2020")]
        for (raw, want) in gamuts {
            check(CI.gamutName(raw) == want, "colour: gamut \"\(raw)\" is \(want) (\(CI.gamutName(raw) ?? "none"))")
        }

        // Sony M01.XML sidecar.
        let sonyXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <NonRealTimeMeta xmlns="urn:schemas-professionalDisc:nonRealTimeMeta:ver.2.20">
          <Device manufacturer="Sony" modelName="ILME-FX6V"/>
          <AcquisitionRecord>
            <Group name="CameraUnitMetadataSet">
              <Item name="CaptureGammaEquation" value="s-log3-cine"/>
              <Item name="CaptureColorPrimaries" value="S-Gamut3Cine"/>
              <Item name="CodingEquations" value="rec709"/>
            </Group>
          </AcquisitionRecord>
        </NonRealTimeMeta>
        """
        let sony = CI.sony(sonyXML)
        check(sony.transfer == "S-Log3" && sony.gamut == "S-Gamut3.Cine" && sony.matrix == "Rec.709" && sony.label == "S-Log3 / S-Gamut3.Cine",
              "colour: Sony XML gives S-Log3 / S-Gamut3.Cine (\(sony.label ?? "none"))")
        let sonyHLG = CI.sony(#"<Item value="hlg3" name="CaptureGammaEquation"/><Item name="CaptureColorPrimaries" value="rec2020"/>"#)
        check(sonyHLG.label == "HLG / Rec.2020" && sonyHLG.gamut == nil && sonyHLG.primaries == "Rec.2020",
              "colour: Sony XML with HLG and Rec.2020, attributes in either order (\(sonyHLG.label ?? "none"))")
        check(CI.sony("<NonRealTimeMeta/>").isEmpty, "colour: a Sony XML without colour items says nothing")

        // Metadata keys that name a gamma or gamut; others are ignored.
        let meta = CI.fromMetadata([(key: "com.example.camera.gamma", value: "V-Log"), (key: "com.example.camera.gamut", value: "V-Gamut"),
                                    (key: "com.apple.quicktime.title", value: "S-Log3 test")])
        check(meta.transfer == "V-Log" && meta.gamut == "V-Gamut", "colour: gamma and gamut from named metadata keys")
        let noMeta = CI.fromMetadata([(key: "com.apple.quicktime.title", value: "S-Log3 test")])
        check(noMeta.transfer == nil && noMeta.gamut == nil, "colour: a log name in a title is not read as the clip's gamma")

        // Camera raw labels.
        check(CI.rawLabel(ext: "braw") == "BRAW" && CI.rawLabel(ext: "R3D") == "R3D" && CI.rawLabel(ext: "ari") == "ARRIRAW"
              && CI.rawLabel(ext: "arx") == "ARRIRAW" && CI.rawLabel(ext: "crm") == "Cinema RAW Light" && CI.rawLabel(ext: "nev") == "N-RAW"
              && CI.rawLabel(ext: "mov") == nil, "colour: camera raw is labelled by extension")
        check(CI.rawLabel(fourCC: "aprn") == "ProRes RAW" && CI.rawLabel(fourCC: "aprh") == "ProRes RAW" && CI.rawLabel(fourCC: "apch") == nil,
              "colour: ProRes RAW is camera raw; ProRes 422 HQ isn't")

        // Chroma and bit depth from codec boxes.
        let avc: [UInt8] = [1, 122, 0, 40, 0xFF, 0xE1, 0, 2, 0x67, 0x7A, 1, 0, 1, 0x68, 0xFE, 0xFA, 0xFA, 0x00]
        let a = CI.avcC(avc)
        check(a?.chroma == 2 && a?.bits == 10, "colour: avcC High 4:2:2 profile reads as 10-bit 4:2:2")
        check(CI.avcC([1, 77, 0, 40, 0xFF, 0xE0, 0])?.bits == 8, "colour: avcC Main profile is 8-bit 4:2:0")
        var hvc = [UInt8](repeating: 0, count: 23)
        hvc[0] = 1
        hvc[16] = 0xFC | 2
        hvc[17] = 0xF8 | 2
        let h = CI.hvcC(hvc)
        check(h?.chroma == 2 && h?.bits == 10 && CI.chromaName(h?.chroma ?? -1) == "4:2:2", "colour: hvcC reads as 10-bit 4:2:2")
        check(CI.chroma(fourCC: "apch") == "4:2:2" && CI.chroma(fourCC: "ap4h") == "4:4:4" && CI.chroma(fourCC: "avc1") == nil,
              "colour: ProRes chroma comes from the codec")

        // How it reads in the report.
        var clip = OffloadReport.Clip(rel: "C0001.MP4", size: 1, hash: "", kind: .video, container: "MP4")
        clip.analyzed = true
        clip.codec = "HEVC"
        clip.bits = 10
        clip.width = 3840
        clip.height = 2160
        clip.fps = 24000.0 / 1001.0
        clip.colorInfo = CI(primaries: "Rec.709", transfer: "S-Log3", matrix: "Rec.709", gamut: "S-Gamut3.Cine", chroma: "4:2:2")
        clip.color = clip.colorInfo.label
        let cell = OffloadReport.formatCell(clip).0
        check(cell == "HEVC 10-bit 4:2:2 · 3840×2160 · 23.976p · S-Log3 / S-Gamut3.Cine", "colour: the clip table's format cell (\(cell))")
        var plain = clip
        plain.colorInfo = CI(primaries: "Rec.709", transfer: "Rec.709", chroma: "4:2:0")
        check(OffloadReport.formatCell(plain).0 == "HEVC 10-bit · 3840×2160 · 23.976p · Rec.709",
              "colour: the table leaves out 4:2:0 (\(OffloadReport.formatCell(plain).0))")
        var braw = OffloadReport.Clip(rel: "A001C002.braw", size: 1, hash: "", kind: .video, container: "BRAW")
        braw.analyzed = true
        braw.readable = false
        braw.note = "Camera raw; not readable by macOS"
        check(OffloadReport.formatCell(braw).0.hasPrefix("Camera raw (BRAW)"), "colour: a BRAW row says camera raw")
        let lines = OffloadReport.footageLines([clip, clip, braw])
        check(lines.first?.contains("S-Log3 / S-Gamut3.Cine") == true && lines.first?.contains("4:2:2") == true,
              "colour: the footage summary groups by colour (\(lines.first ?? "none"))")
        check(lines.contains("Shot in S-Log3 / S-Gamut3.Cine: needs a log-to-Rec.709 transform in grading."),
              "colour: the footage summary says log needs a transform")
        check(lines.contains { $0.hasPrefix("Camera raw (BRAW)") }, "colour: the footage summary says raw is set in grading")
        var hdrClip = plain
        hdrClip.colorInfo = CI(primaries: "Rec.2020", transfer: "HLG", chroma: "4:2:0")
        check(OffloadReport.footageLines([hdrClip]).contains { $0.hasPrefix("HLG: an HDR picture") }, "colour: HLG is called out as HDR")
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
