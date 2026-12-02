import Foundation
import AppKit

// The integrity report: a PDF saying what an integrity check found, file by file, with the same
// footage technicals and contact sheet as the offload report. Page 1 is a complete summary; a long
// file list continues on the pages after.

enum IntegrityReport {
    typealias Ink = OffloadReport.Ink
    typealias Canvas = OffloadReport.Canvas

    struct Input {
        var roots: [String]
        var items: [IntegrityItem]
        var started: Date
        var finished: Date
        var decode: Bool
        var stopped: Bool
    }

    /// Makes the report and saves it in each checked folder (or ~/Documents/Stowmap Reports when a folder is on a
    /// camera card, read-only or not writable). Returns where it was saved. Blocking; call off the main thread.
    static func make(_ input: Input, keepGoing: @escaping () -> Bool = { true }) -> [String] {
        let name = title(input.roots)
        guard let pdf = render(input, name: name, keepGoing: keepGoing), keepGoing() else { return [] }
        let fileName = "\(OffloadReport.safeFileName(name)) – Integrity Report \(stamp(input.finished))"
        var written: [String] = []
        var savedInFallback = false
        for folder in folders(for: input.roots) {
            if let folder, let p = OffloadReport.save(pdf, into: folder, name: fileName) {
                written.append(p)
            } else if !savedInFallback, let fallback = fallbackFolder(),
                      let p = OffloadReport.save(pdf, into: fallback, name: fileName) {
                written.append(p)
                savedInFallback = true
            }
        }
        return written
    }

    /// The report as PDF data, for Save Report….
    static func data(_ input: Input) -> Data? { render(input, name: title(input.roots), keepGoing: { true }) }

    static func suggestedName(_ input: Input) -> String {
        "\(OffloadReport.safeFileName(title(input.roots))) – Integrity Report \(stamp(input.finished)).pdf"
    }

    static func title(_ roots: [String]) -> String {
        guard let first = roots.first else { return "Integrity check" }
        var name = (first as NSString).lastPathComponent
        if first == "/" || name.isEmpty { name = "Startup disk" }
        if let v = (try? URL(fileURLWithPath: first).resourceValues(forKeys: [.volumeNameKey]))?.volumeName,
           (first as NSString).deletingLastPathComponent == "/Volumes" { name = v }
        switch roots.count {
        case 1: return name
        case 2: return "\(name) and \((roots[1] as NSString).lastPathComponent)"
        default: return "\(name) and \(roots.count - 1) more"
        }
    }

    private static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HHmm"
        return f.string(from: d)
    }

    /// Where each root's report goes; nil means "use the fallback folder".
    static func folders(for roots: [String]) -> [String?] {
        let fm = FileManager.default
        return roots.map { root -> String? in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: root, isDirectory: &isDir) else { return nil }
            let folder = isDir.boolValue ? root : (root as NSString).deletingLastPathComponent
            let url = URL(fileURLWithPath: folder)
            if let vol = (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume, CardDetect.isCardVolume(vol) {
                return nil      // never write onto a camera card
            }
            if (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true { return nil }
            return fm.isWritableFile(atPath: folder) ? folder : nil
        }
    }

    static func fallbackFolder() -> String? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let dir = docs.appendingPathComponent("Stowmap Reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    // MARK: - The pages

    private struct Row {
        var name: String
        var start: String
        var length: String
        var format: String
        var formatMuted: Bool
        var size: String
        var result: String
        var problem: Bool
    }

    private static func render(_ input: Input, name: String, keepGoing: @escaping () -> Bool) -> Data? {
        let items = input.items.sorted { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }

        // Footage technicals and thumbnails for the media files, read where they are.
        var clips: [OffloadReport.Clip] = []
        var clipFor: [String: Int] = [:]
        for it in items {
            guard let k = OffloadReport.kind(of: it.name), it.path.hasPrefix("/") else { continue }
            clipFor[it.path] = clips.count
            clips.append(OffloadReport.Clip(rel: String(it.path.dropFirst()), size: it.size, hash: "", kind: k,
                                            container: (it.name as NSString).pathExtension.uppercased()))
        }
        clips = OffloadReport.analyzeAll(clips, root: "/", keepGoing: keepGoing)
        guard keepGoing() else { return nil }

        let W = OffloadReport.pageW, H = OffloadReport.pageH, margin = OffloadReport.margin
        let footerTop = OffloadReport.footerTop, rowH = OffloadReport.rowH
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return nil }
        var box = CGRect(x: 0, y: 0, width: W, height: H)
        let info: [CFString: Any] = [kCGPDFContextTitle: "\(name) – Integrity Report", kCGPDFContextCreator: "Stowmap"]
        guard let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary) else { return nil }
        let page = Canvas(ctx)
        let cw = W - margin * 2
        let x0 = margin
        func sys(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { NSFont.systemFont(ofSize: size, weight: weight) }
        func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) }
        let plural = OffloadReport.plural

        // Facts
        var counts: [IntegrityVerdict: Int] = [:]
        for it in items { counts[it.finding.verdict, default: 0] += 1 }
        let problems = items.filter(\.isProblem)
        let damaged = counts[.damaged] ?? 0, suspect = counts[.suspect] ?? 0
        let good = counts[.good] ?? 0, readOnly = counts[.readable] ?? 0
        let clean = problems.isEmpty && !input.stopped
        let totalBytes = items.reduce(Int64(0)) { $0 + $1.size }
        let videos = clips.filter { $0.kind == .video }
        let stills = clips.filter { $0.kind == .still }
        let footageSeconds = videos.compactMap(\.duration).reduce(0, +)
        let took = input.finished.timeIntervalSince(input.started)
        let date = DateFormatter()
        date.dateStyle = .long
        date.timeStyle = .short
        let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String).map { " " + $0 } ?? ""

        // How the files were checked, strongest checks first.
        var methods: [String: Int] = [:]
        for it in items where !it.finding.method.isEmpty { methods[it.finding.method, default: 0] += 1 }
        let methodLines = methods.sorted { $0.value > $1.value }

        // Table rows: every file, with its technicals when it is media.
        var rows: [Row] = []
        for it in items.prefix(OffloadReport.maxTableRows) {
            var fmt = it.finding.format.isEmpty ? (it.name as NSString).pathExtension.uppercased() : it.finding.format
            var muted = it.finding.format.isEmpty
            var start = "", length = ""
            if let ci = clipFor[it.path] {
                let c = clips[ci]
                if c.analyzed && c.readable && c.note == nil {
                    (fmt, muted) = OffloadReport.formatCell(c)
                    if !muted { fmt = OffloadReport.formatWithSettings(fmt, c, width: 208, fontSize: 7.5) }   // camera settings, only if they fit
                }
                start = c.timecode ?? ""
                length = c.duration.map { OffloadReport.clockText($0) } ?? ""
            }
            var result = it.finding.verdict.title
            if it.restoredFrom != nil { result = "Restored" }
            else if !it.finding.method.isEmpty && !it.isProblem { result += " · " + shortMethod(it.finding.method) }
            rows.append(Row(name: it.rel, start: start, length: length, format: fmt, formatMuted: muted,
                            size: Fmt.bytes(it.size), result: result, problem: it.isProblem && it.restoredFrom == nil))
        }
        let leftOut = items.count - rows.count

        let colW: [CGFloat] = [104, 54, 40, 214, 46, cw - (104 + 54 + 40 + 214 + 46)]
        var colX: [CGFloat] = []
        var cx = x0
        for w in colW { colX.append(cx); cx += w }
        func tableHeader(_ y: CGFloat) -> CGFloat {
            for (k, t) in ["File", "Start", "Length", "Format", "Size", "Result"].enumerated() {
                page.text(t, sys(7, .semibold), Ink.muted, x: colX[k] + (k == 0 ? 0 : 4), y: y, w: colW[k] - 6,
                          align: k == 4 ? .right : .left)
            }
            page.rule(x: x0, y: y + 12, w: cw)
            return y + 15
        }
        func tableRow(_ r: Row, _ y: CGFloat, shaded: Bool) {
            if r.problem { page.fill(NSRect(x: x0 - 4, y: y - 1.5, width: cw + 8, height: rowH), Ink.badWash, radius: 2) }
            else if shaded { page.fill(NSRect(x: x0 - 4, y: y - 1.5, width: cw + 8, height: rowH), Ink.wash, radius: 2) }
            page.text(r.name, sys(7.5, .medium), Ink.text, x: colX[0], y: y, w: colW[0] - 4, truncate: .byTruncatingMiddle)
            page.text(r.start, digits(7.5), Ink.text, x: colX[1] + 4, y: y, w: colW[1] - 6)
            page.text(r.length, digits(7.5), Ink.text, x: colX[2] + 4, y: y, w: colW[2] - 6)
            // A long format line is set a little smaller rather than losing its colour part at the end.
            let fw = colW[3] - 6
            let natural = page.width(r.format, sys(7.5))
            let fsize: CGFloat = natural <= fw ? 7.5 : max(6, 7.5 * fw / natural)
            page.text(r.format, sys(fsize), r.formatMuted ? Ink.muted : Ink.text, x: colX[3] + 4, y: y + (7.5 - fsize) / 2, w: fw)
            page.text(r.size, digits(7.5), Ink.text, x: colX[4] + 4, y: y, w: colW[4] - 6, align: .right)
            page.text(r.result, sys(7, r.problem ? .semibold : .regular), r.problem ? Ink.bad : Ink.secondary,
                      x: colX[5] + 6, y: y, w: colW[5] - 6)
        }
        func footer(_ number: Int, of total: Int) {
            page.rule(x: x0, y: footerTop, w: cw)
            let note = "Stowmap" + version + "  ·  " + date.string(from: input.finished) + "  ·  The files checked were only read, never changed."
            page.text(note, sys(7), Ink.muted, x: x0, y: footerTop + 8, w: cw - 70)
            page.text("Page \(number) of \(total)", digits(7), Ink.muted, x: x0 + cw - 70, y: footerTop + 8, w: 70, align: .right)
        }

        // MARK: page 1
        page.beginPage()
        var y: CGFloat = 38
        page.fill(NSRect(x: x0, y: y, width: 26, height: 3), Ink.accent, radius: 1.5)
        y += 11
        page.text("Integrity report", sys(9.5, .semibold), Ink.accentText, x: x0, y: y, w: cw / 2)
        page.text("Stowmap", sys(9.5, .semibold), Ink.muted, x: x0 + cw / 2, y: y, w: cw / 2, align: .right)
        y += 15
        y += page.title(name, x: x0, y: y, w: cw) + 2
        var when = date.string(from: input.finished)
        if took > 0 { when += "  ·  took \(Fmt.duration(took))" }
        if took > 1 && totalBytes > 0 { when += String(format: ", %.0f MB/s", Double(totalBytes) / took / 1_000_000) }
        page.text(when, digits(10), Ink.secondary, x: x0, y: y, w: cw)
        y += 22

        // Status band.
        let status: String
        if input.stopped {
            status = "Stopped before the end. \(plural(items.count, "file was", "files were")) checked."
        } else if clean {
            status = "No damage found in \(plural(items.count, "file", "files"))."
        } else {
            var parts: [String] = []
            if damaged > 0 { parts.append("\(Fmt.count(damaged)) damaged") }
            if suspect > 0 { parts.append("\(Fmt.count(suspect)) suspect") }
            status = "\(plural(problems.count, "file needs", "files need")) attention: \(parts.joined(separator: ", "))."
        }
        let bandH: CGFloat = 32
        page.fill(NSRect(x: x0, y: y, width: cw, height: bandH), clean ? Ink.goodWash : Ink.badWash, radius: 7)
        page.badge(center: CGPoint(x: x0 + 18, y: y + bandH / 2), radius: 7.5, good: clean)
        page.text(status, sys(12, .semibold), clean ? Ink.good : Ink.bad, x: x0 + 34, y: y + 9, w: cw - 46)
        y += bandH + 16

        // Four facts.
        let footageValue = !videos.isEmpty ? plural(videos.count, "clip", "clips")
            : (!stills.isEmpty ? plural(stills.count, "still", "stills") : "No clips")
        let footageSub = footageSeconds > 0 ? "\(OffloadReport.longDuration(footageSeconds)) of video" : ""
        var resultSub: [String] = []
        if readOnly > 0 { resultSub.append("\(Fmt.count(readOnly)) read only") }
        if suspect > 0 { resultSub.append("\(Fmt.count(suspect)) suspect") }
        if damaged > 0 { resultSub.append("\(Fmt.count(damaged)) damaged") }
        let facts: [(String, String, String)] = [
            ("Checked", input.roots.count == 1 ? name : plural(input.roots.count, "folder", "folders"),
             input.roots.first.map { input.roots.count > 1 ? "\($0) and more" : $0 } ?? ""),
            ("Files", Fmt.count(items.count), Fmt.bytes(totalBytes)),
            ("Footage", footageValue, footageSub),
            ("Good", Fmt.count(good), resultSub.isEmpty ? "Nothing else to report" : resultSub.joined(separator: " · ")),
        ]
        let factW = cw / 4
        for (k, f) in facts.enumerated() {
            let fx = x0 + CGFloat(k) * factW
            if k > 0 { page.fill(NSRect(x: fx - 8, y: y + 2, width: 0.5, height: 40), Ink.rule) }
            page.text(f.0, sys(8, .medium), Ink.muted, x: fx, y: y, w: factW - 14)
            page.text(f.1, digits(15, .semibold), Ink.text, x: fx, y: y + 12, w: factW - 14,
                      truncate: k == 0 ? .byTruncatingMiddle : .byTruncatingTail)
            page.text(f.2, digits(8.5), Ink.secondary, x: fx, y: y + 32, w: factW - 14, truncate: .byTruncatingMiddle)
        }
        y += 58

        // How each file was checked.
        if !methodLines.isEmpty {
            page.text("How the files were checked", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw)
            y += 14
            var line = methodLines.prefix(4).map { "\($0.key): \(Fmt.count($0.value))" }.joined(separator: "  ·  ")
            if methodLines.count > 4 { line += "  ·  other checks: \(Fmt.count(methodLines.dropFirst(4).reduce(0) { $0 + $1.value }))" }
            y += page.text(line, sys(9.5, .medium), Ink.text, x: x0, y: y, w: cw, lines: 2) + 3
            if input.decode {
                y += page.text("Every video frame was decoded, not just parsed.", sys(9), Ink.secondary, x: x0, y: y, w: cw) + 3
            }
            y += 6
        }

        // What needs attention, by name.
        if !problems.isEmpty {
            page.text("Needs attention", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw)
            y += 14
            for it in problems.prefix(6) {
                page.badge(center: CGPoint(x: x0 + 5, y: y + 6), radius: 4.5, good: it.restoredFrom != nil)
                var line = "\(it.rel): \(it.finding.verdict.title.lowercased())"
                if !it.finding.detail.isEmpty { line += ". " + it.finding.detail }
                if let from = it.restoredFrom {
                    line += " Restored from \(from)."
                } else if let copy = it.copies.first(where: \.isClean) {
                    line += " A clean copy is at \(copy.path)."
                }
                y += page.text(line, sys(9), it.restoredFrom != nil ? Ink.text : Ink.bad, x: x0 + 16, y: y, w: cw - 16, lines: 2) + 4
            }
            if problems.count > 6 {
                y += page.text("…and \(plural(problems.count - 6, "more file", "more files")), marked in the table.",
                               sys(9), Ink.bad, x: x0 + 16, y: y, w: cw - 16) + 4
            }
            y += 4
        }

        y += 2
        page.rule(x: x0, y: y, w: cw)
        y += 12

        // Footage.
        let lines = OffloadReport.footageLines(clips)
        if !lines.isEmpty {
            page.text("Footage", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw)
            y += 14
            for (k, line) in lines.prefix(6).enumerated() {
                let aside = line.contains("macOS") || line.contains("analyzed")
                let f = k == 0 ? sys(12.5, .semibold) : sys(10, aside ? .regular : .medium)
                y += page.text(line.replacingOccurrences(of: "listed with size and checksum", with: "checked, not analyzed"),
                               f, aside ? Ink.secondary : Ink.text, x: x0, y: y, w: cw) + 3
            }
            y += OffloadReport.drawCameraLines(page, clips: clips, x: x0, y: y, w: cw, limit: 2)
            y += 8
        }

        // Contact sheet, leaving the table room to start.
        let thumbs = clips.filter { $0.thumb != nil }
        let tableReserve: CGFloat = rows.isEmpty ? 0 : 16 + 15 + rowH * 5
        if !thumbs.isEmpty {
            let cols = thumbs.count <= 8 ? 4 : 6
            let gap: CGFloat = 8
            let cellW = (cw - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let imgH = (cellW * 9 / 16).rounded()
            let cellH = imgH + 26 + OffloadReport.cameraCaptionExtra(thumbs)
            let lookExtra: CGFloat = LookTransform.reportLine(thumbs.map(\.look)) == nil ? 0 : 9
            let room = footerTop - 12 - y - 16 - lookExtra - tableReserve
            let useRows = min(max(0, Int(room / (cellH + 6))), (thumbs.count + cols - 1) / cols)
            if useRows > 0 {
                page.text("Contact sheet", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw / 2)
                y += 14
                // The look the thumbnails were shown with ("Log clips shown with a Rec.709 look"); none for as shot.
                if let look = LookTransform.reportLine(thumbs.map(\.look)) {
                    page.text(look, sys(7.5), Ink.muted, x: x0, y: y - 3, w: cw)
                    y += 9
                }
                for (k, c) in thumbs.prefix(useRows * cols).enumerated() {
                    let tx = x0 + CGFloat(k % cols) * (cellW + gap)
                    let ty = y + CGFloat(k / cols) * (cellH + 6)
                    if let img = c.thumb { page.picture(img, in: NSRect(x: tx, y: ty, width: cellW, height: imgH)) }
                    page.text(c.name, sys(7.5, .semibold), Ink.text, x: tx, y: ty + imgH + 4, w: cellW, truncate: .byTruncatingMiddle)
                    var meta: [String] = []
                    if let tc = c.timecode { meta.append(tc) }
                    if let d = c.duration { meta.append(OffloadReport.clockText(d)) }
                    if meta.isEmpty && c.width > 0 { meta.append("\(c.width)×\(c.height)") }
                    page.text(meta.joined(separator: "  ·  "), digits(7), Ink.secondary, x: tx, y: ty + imgH + 14, w: cellW)
                    OffloadReport.drawCameraCaption(page, c, x: tx, y: ty + imgH + 24, w: cellW)
                }
                y += CGFloat(useRows) * (cellH + 6) + 8
            }
        }

        // File table: what fits on page 1, the rest after.
        var page1Rows = 0
        if !rows.isEmpty {
            page1Rows = min(rows.count, max(0, Int((footerTop - 10 - (y + 31)) / rowH)))
        }
        let contTop: CGFloat = 38 + 30 + 15
        let perPage = max(1, Int((footerTop - 10 - contTop) / rowH))
        let rest = rows.count - page1Rows
        let totalPages = 1 + (rest > 0 ? (rest + perPage - 1) / perPage : 0)
        if !rows.isEmpty {
            page.text("Files", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw / 2)
            if rest > 0 { page.text("continues on page 2", sys(8), Ink.muted, x: x0 + cw / 2, y: y, w: cw / 2, align: .right) }
            y = tableHeader(y + 16)
            for (k, r) in rows.prefix(page1Rows).enumerated() {
                tableRow(r, y, shaded: k % 2 == 1)
                y += rowH
            }
        }
        if leftOut > 0 && rest == 0 && y + rowH < footerTop - 4 {
            page.text("…and \(plural(leftOut, "more file", "more files")).", sys(7.5), Ink.muted, x: x0, y: y + 2, w: cw)
        }
        footer(1, of: totalPages)
        page.endPage()

        // MARK: continuation pages
        var index = page1Rows
        var number = 2
        while index < rows.count {
            page.beginPage()
            page.text("Integrity report  ·  \(name)", sys(8.5, .semibold), Ink.accentText, x: x0, y: 38, w: cw)
            page.text("Files, continued", sys(13, .semibold), Ink.text, x: x0, y: 52, w: cw)
            var py = tableHeader(contTop - 15)
            let end = min(rows.count, index + perPage)
            for (k, r) in rows[index..<end].enumerated() {
                tableRow(r, py, shaded: k % 2 == 1)
                py += rowH
            }
            index = end
            if index >= rows.count && leftOut > 0 && py + rowH < footerTop - 4 {
                page.text("…and \(plural(leftOut, "more file", "more files")).", sys(7.5), Ink.muted, x: x0, y: py + 2, w: cw)
            }
            footer(number, of: totalPages)
            page.endPage()
            number += 1
        }
        ctx.closePDF()
        return data as Data
    }

    /// "Every frame parsed" stays; long method names are trimmed for the table.
    private static func shortMethod(_ m: String) -> String {
        m.count <= 18 ? m : String(m.prefix(17)) + "…"
    }
}
