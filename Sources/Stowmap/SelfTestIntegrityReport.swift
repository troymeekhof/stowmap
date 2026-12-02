import Foundation
import PDFKit

// Self-test for the integrity report: a real movie and a damaged file, rendered and saved into the checked folder.
enum IntegrityReportTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let root = base + "/integrity-report/Card A001"
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        let movie = root + "/C0001.mov"
        let made = TestClip.write(movie, width: 160, height: 90, fps: 25, frames: 25, startFrame: 90_000,
                                  audio: false, timecode: .single).ok
        let broken = root + "/C0002.mov"
        fm.createFile(atPath: broken, contents: Data(repeating: 0, count: 4096))
        let notes = root + "/notes.txt"
        fm.createFile(atPath: notes, contents: Data("hello".utf8))

        func size(_ p: String) -> Int64 { ((try? fm.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0 }
        var items: [IntegrityItem] = []
        if made {
            items.append(IntegrityItem(id: 0, path: movie, rel: "C0001.mov", size: size(movie),
                                       finding: .good("H.264 · MOV · 160×90", "Every frame parsed")))
        }
        items.append(IntegrityItem(id: 1, path: broken, rel: "C0002.mov", size: size(broken),
                                   finding: IntegrityFinding(verdict: .damaged, format: "MOV", method: "Read every byte",
                                                             detail: "The file is only zeros.")))
        items.append(IntegrityItem(id: 2, path: notes, rel: "notes.txt", size: size(notes),
                                   finding: .good("", "Read every byte")))
        let input = IntegrityReport.Input(roots: [root], items: items, started: Date().addingTimeInterval(-5),
                                          finished: Date(), decode: false, stopped: false)

        check(IntegrityReport.title([root]) == "Card A001", "integrity report: named after the folder checked")
        check(IntegrityReport.folders(for: [root]).first == .some(root), "integrity report: saved in a writable checked folder")

        let paths = IntegrityReport.make(input)
        check(paths.count == 1 && paths[0].hasPrefix(root + "/") && paths[0].hasSuffix(".pdf"),
              "integrity report: a PDF is written in the checked folder (\((paths.first.map { ($0 as NSString).lastPathComponent }) ?? "none"))")
        let leftovers = ((try? fm.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasSuffix(".stowmap-partial") }
        check(leftovers.isEmpty, "integrity report: no temporary file is left behind")
        if let p = paths.first, let doc = PDFDocument(url: URL(fileURLWithPath: p)) {
            check(doc.pageCount >= 1, "integrity report: opens in PDFKit (\(doc.pageCount) page\(doc.pageCount == 1 ? "" : "s"))")
            let text = doc.page(at: 0)?.string ?? ""
            check(text.contains("Integrity report") && text.contains("Card A001"), "integrity report: page 1 has the title and folder")
            check(text.contains("1 file needs attention") && text.contains("C0002.mov"),
                  "integrity report: names the damaged file")
            if made {
                check(text.contains("01:00:00:00"), "integrity report: the movie's timecode is in the table")
            }
        } else {
            check(false, "integrity report: opens in PDFKit")
        }

        // A long list continues on more pages.
        var many = items
        for i in 0..<160 {
            many.append(IntegrityItem(id: 10 + i, path: notes, rel: "folder/file \(i).txt", size: 5, finding: .good("", "Read every byte")))
        }
        let long = IntegrityReport.Input(roots: [root], items: many, started: Date(), finished: Date(), decode: true, stopped: false)
        if let d = IntegrityReport.data(long), let doc = PDFDocument(data: d) {
            check(doc.pageCount >= 2, "integrity report: a long file list continues on page 2 (\(doc.pageCount) pages)")
        } else {
            check(false, "integrity report: long list renders")
        }
    }
}
