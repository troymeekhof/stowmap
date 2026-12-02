import Foundation
import AppKit

// Drawing for the offload report: US Letter portrait, white page, near-black type, one warm accent.
// Page 1 is the whole story on its own; a long clip list continues on the pages after it.

extension OffloadReport {
    enum Ink {
        static let text = NSColor(srgbRed: 0.10, green: 0.09, blue: 0.08, alpha: 1)
        static let secondary = NSColor(srgbRed: 0.40, green: 0.37, blue: 0.33, alpha: 1)
        static let muted = NSColor(srgbRed: 0.58, green: 0.55, blue: 0.50, alpha: 1)
        static let rule = NSColor(srgbRed: 0.88, green: 0.86, blue: 0.82, alpha: 1)
        static let wash = NSColor(srgbRed: 0.968, green: 0.958, blue: 0.944, alpha: 1)
        static let accent = NSColor(srgbRed: 0.91, green: 0.65, blue: 0.36, alpha: 1)       // #e8a65b
        static let accentText = NSColor(srgbRed: 0.70, green: 0.44, blue: 0.15, alpha: 1)
        static let good = NSColor(srgbRed: 0.15, green: 0.52, blue: 0.32, alpha: 1)
        static let goodWash = NSColor(srgbRed: 0.91, green: 0.96, blue: 0.93, alpha: 1)
        static let bad = NSColor(srgbRed: 0.76, green: 0.20, blue: 0.15, alpha: 1)
        static let badWash = NSColor(srgbRed: 0.99, green: 0.93, blue: 0.91, alpha: 1)
    }

    static let pageW: CGFloat = 612
    static let pageH: CGFloat = 792
    static let margin: CGFloat = 40
    static let footerTop: CGFloat = 792 - 44
    static let rowH: CGFloat = 13

    /// One row of the clip table.
    private struct Row {
        var name: String
        var start: String
        var length: String
        var format: String
        var formatMuted: Bool
        var size: String
        var hash: String
    }

    /// Draws into a PDF page with a top-left origin, so layout reads top to bottom.
    final class Canvas {
        let ctx: CGContext
        init(_ ctx: CGContext) { self.ctx = ctx }

        func beginPage() {
            ctx.beginPDFPage(nil)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: OffloadReport.pageH)
            ctx.scaleBy(x: 1, y: -1)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        }

        func endPage() {
            NSGraphicsContext.restoreGraphicsState()
            ctx.restoreGState()
            ctx.endPDFPage()
        }

        /// Draws text in a box `w` wide starting at (x, y) and returns the height used.
        @discardableResult
        func text(_ s: String, _ font: NSFont, _ color: NSColor, x: CGFloat, y: CGFloat, w: CGFloat,
                  align: NSTextAlignment = .left, lines: Int = 1, truncate: NSLineBreakMode = .byTruncatingTail) -> CGFloat {
            guard !s.isEmpty, w > 0 else { return 0 }
            let p = NSMutableParagraphStyle()
            p.alignment = align
            p.lineBreakMode = lines == 1 ? truncate : .byWordWrapping
            let a = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
            let lineH = ceil(font.ascender - font.descender + font.leading)
            var h = lineH
            if lines > 1 {
                let b = a.boundingRect(with: NSSize(width: w, height: lineH * CGFloat(lines)),
                                       options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                h = min(ceil(b.height), lineH * CGFloat(lines))
            }
            a.draw(with: NSRect(x: x, y: y, width: w, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                   context: nil)
            return h
        }

        /// The report title, never cut off: shrinks from 24 pt (to 16 pt at least) to fit two lines, then wraps
        /// onto as many lines as it needs. Returns the height used.
        @discardableResult
        func title(_ s: String, x: CGFloat, y: CGFloat, w: CGFloat) -> CGFloat {
            var size: CGFloat = 24
            while size > 16 && width(s, NSFont.systemFont(ofSize: size, weight: .semibold)) > w * 2 - 20 { size -= 1 }
            let font = NSFont.systemFont(ofSize: size, weight: .semibold)
            return text(s, font, OffloadReport.Ink.text, x: x, y: y, w: w, lines: 6)
        }

        func width(_ s: String, _ font: NSFont) -> CGFloat {
            ceil((s as NSString).size(withAttributes: [.font: font]).width)
        }

        func fill(_ r: NSRect, _ color: NSColor, radius: CGFloat = 0) {
            color.setFill()
            if radius > 0 { NSBezierPath(roundedRect: r, xRadius: radius, yRadius: radius).fill() } else { NSBezierPath.fill(r) }
        }

        func rule(x: CGFloat, y: CGFloat, w: CGFloat) {
            fill(NSRect(x: x, y: y, width: w, height: 0.5), Ink.rule)
        }

        /// A filled circle with a tick (good) or an exclamation mark (attention).
        func badge(center: CGPoint, radius: CGFloat, good: Bool) {
            (good ? Ink.good : Ink.bad).setFill()
            NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)).fill()
            NSColor.white.setStroke()
            let path = NSBezierPath()
            path.lineWidth = max(1, radius * 0.28)
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            if good {
                path.move(to: CGPoint(x: center.x - radius * 0.45, y: center.y + radius * 0.02))
                path.line(to: CGPoint(x: center.x - radius * 0.1, y: center.y + radius * 0.38))
                path.line(to: CGPoint(x: center.x + radius * 0.48, y: center.y - radius * 0.36))
            } else {
                path.move(to: CGPoint(x: center.x, y: center.y - radius * 0.5))
                path.line(to: CGPoint(x: center.x, y: center.y + radius * 0.12))
                path.move(to: CGPoint(x: center.x, y: center.y + radius * 0.46))
                path.line(to: CGPoint(x: center.x, y: center.y + radius * 0.48))
            }
            path.stroke()
        }

        /// Fills the box with the picture (cropped) when it is landscape; fits it on a wash otherwise.
        func picture(_ img: CGImage, in box: NSRect) {
            fill(box, Ink.wash, radius: 3)
            let iw = CGFloat(img.width), ih = CGFloat(img.height)
            guard iw > 0, ih > 0 else { return }
            let landscape = iw / ih >= 1.3
            let s = landscape ? max(box.width / iw, box.height / ih) : min(box.width / iw, box.height / ih)
            let w = iw * s, h = ih * s
            let r = CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h)
            ctx.saveGState()
            ctx.addPath(CGPath(roundedRect: box, cornerWidth: 3, cornerHeight: 3, transform: nil))
            ctx.clip()
            // The page is flipped; flip once more around the picture so it is drawn the right way up.
            ctx.translateBy(x: r.minX, y: r.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            ctx.restoreGState()
        }
    }

    // MARK: - Words and numbers

    static func clockText(_ seconds: Double) -> String {
        let t = max(0, Int(seconds.rounded()))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, (t % 3600) / 60, t % 60)
                         : String(format: "%d:%02d", t / 60, t % 60)
    }

    static func longDuration(_ seconds: Double) -> String {
        let t = max(0, Int(seconds.rounded()))
        if t >= 3600 { return (t % 3600) / 60 == 0 ? "\(t / 3600) hr" : "\(t / 3600) hr \((t % 3600) / 60) min" }
        if t >= 60 { return t % 60 == 0 ? "\(t / 60) min" : "\(t / 60) min \(t % 60) s" }
        return "\(t) s"
    }

    static func fpsText(_ fps: Double) -> String {
        if abs(fps - fps.rounded()) < 0.005 { return String(format: "%.0f", fps) }
        var s = String(format: "%.3f", fps)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    static func kHz(_ rate: Double) -> String {
        let k = rate / 1000
        return abs(k - k.rounded()) < 0.05 ? String(format: "%.0f kHz", k) : String(format: "%.1f kHz", k)
    }

    static func plural(_ n: Int, _ one: String, _ many: String) -> String { "\(Fmt.count(n)) \(n == 1 ? one : many)" }

    /// "HEVC 10-bit 4:2:2", "ProRes 422 HQ 10-bit". The chroma is left out when the codec name already says it,
    /// and in the table also when it is the everyday 4:2:0.
    static func codecText(_ c: Clip, table: Bool = false) -> String? {
        guard let codec = c.codec else { return nil }
        guard c.kind == .video else { return codec }
        var s = codec
        if let b = c.bits { s += " \(b)-bit" }
        if let ch = c.colorInfo.chroma, !codec.contains("422"), !codec.contains("4444"), !codec.contains("RAW"),
           !(table && ch == "4:2:0") {
            s += " " + ch
        }
        return s
    }

    static func audioText(_ c: Clip) -> String {
        var parts: [String] = []
        if c.channels > 0 { parts.append("\(c.channels) ch") }
        if c.sampleRate > 0 { parts.append(kHz(c.sampleRate)) }
        if c.audioBits > 0 { parts.append("\(c.audioBits)-bit") }
        return parts.joined(separator: " · ")
    }

    /// Compact technicals for the table and contact sheet, colour last:
    /// "HEVC 10-bit 4:2:2 · 3840×2160 · 23.976p · S-Log3 / S-Gamut3.Cine".
    static func formatCell(_ c: Clip) -> (String, Bool) {
        if !c.readable, let raw = c.colorInfo.raw ?? ColorInfo.rawLabel(ext: c.container) {
            return ("Camera raw (\(raw)) · colour is set in grading", true)
        }
        if !c.readable { return ("\(c.container) · \(c.note ?? "Not readable by macOS")", true) }
        if !c.analyzed { return ("\(c.container) · not analyzed", true) }
        if let note = c.note { return ("\(c.container) · \(note)", true) }
        var parts: [String] = []
        switch c.kind {
        case .video:
            if let t = codecText(c, table: true) { parts.append(t) }
            if c.width > 0 { parts.append("\(c.width)×\(c.height)") }
            if let f = c.fps { parts.append(fpsText(f) + "p") }
            if let col = c.colorInfo.label ?? c.color { parts.append(col) }
        case .still:
            if let t = codecText(c) { parts.append(t) }
            if c.width > 0 { parts.append("\(c.width)×\(c.height)") }
        case .audio:
            if let t = codecText(c) { parts.append(t) }
            let a = audioText(c)
            if !a.isEmpty { parts.append(a) }
        }
        return (parts.isEmpty ? c.container : parts.joined(separator: " · "), false)
    }

    private static func shortHash(_ h: String) -> String {
        h.count <= 12 ? h : "\(h.prefix(5))…\(h.suffix(5))"
    }

    private static func problemText(_ s: FileState) -> String {
        switch s {
        case .mismatch: return "read back differently"
        case .existsDifferent: return "a different file is already there"
        case .failed(let why): return why.prefix(1).lowercased() + why.dropFirst()
        default: return "not finished"
        }
    }

    /// The footage in a few lines: one per format, then stills, audio and anything macOS couldn't read.
    static func footageLines(_ clips: [Clip]) -> [String] {
        var lines: [String] = []
        let videos = clips.filter { $0.kind == .video && $0.readable && $0.analyzed && $0.note == nil }
        var groups: [(key: String, count: Int, rate: Double, rated: Int)] = []
        for c in videos {
            var parts: [String] = []
            if let t = codecText(c) { parts.append(t) }
            if c.width > 0 { parts.append("\(c.width)×\(c.height)") }
            if let f = c.fps { parts.append(fpsText(f) + " fps") }
            if let col = c.colorInfo.label ?? c.color { parts.append(col) }
            if let m = c.colorInfo.matrixNote { parts.append(m) }
            if c.colorInfo.fullRange == true { parts.append("full range") }
            let key = parts.joined(separator: " · ")
            if let i = groups.firstIndex(where: { $0.key == key }) {
                groups[i].count += 1
                if let r = c.dataRate { groups[i].rate += r; groups[i].rated += 1 }
            } else {
                groups.append((key, 1, c.dataRate ?? 0, c.dataRate == nil ? 0 : 1))
            }
        }
        groups.sort { $0.count > $1.count }
        for g in groups.prefix(4) {
            var line = plural(g.count, "clip", "clips")
            if !g.key.isEmpty { line += " · " + g.key }
            if g.rated > 0 { line += String(format: " · about %.0f Mb/s", g.rate / Double(g.rated) / 1_000_000) }
            lines.append(line)
        }
        if groups.count > 4 {
            lines.append("\(plural(groups.dropFirst(4).reduce(0) { $0 + $1.count }, "more clip", "more clips")) in other formats")
        }
        // What the colour means goes under the formats; with no readable video it follows the files macOS can't open.
        let colour = colorLines(clips)
        if !groups.isEmpty { lines += colour }

        let stills = clips.filter { $0.kind == .still && $0.readable && $0.analyzed }
        if !stills.isEmpty {
            var kinds: [String: Int] = [:]
            for s in stills { kinds[s.codec ?? s.container, default: 0] += 1 }
            let top = kinds.sorted { $0.value > $1.value }.prefix(3).map(\.key).joined(separator: ", ")
            var line = "\(plural(stills.count, "still", "stills")) · \(top)"
            if let big = stills.max(by: { $0.width * $0.height < $1.width * $1.height }), big.width > 0 {
                line += " · up to \(big.width)×\(big.height)"
            }
            lines.append(line)
        }

        let audio = clips.filter { $0.kind == .audio && $0.readable && $0.analyzed }
        if !audio.isEmpty {
            var line = plural(audio.count, "audio file", "audio files")
            if let first = audio.first {
                let a = [codecText(first), audioText(first)].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                if !a.isEmpty { line += " · " + a }
            }
            lines.append(line)
        }

        let unreadable = clips.filter { !$0.readable }
        if !unreadable.isEmpty {
            let exts = Array(Set(unreadable.map(\.container))).sorted().joined(separator: ", ")
            lines.append("\(plural(unreadable.count, "file", "files")) macOS can't open (\(exts)); listed with size and checksum")
        }
        if groups.isEmpty { lines += colour }
        let skipped = clips.filter { !$0.analyzed || $0.note == "Took too long to read" }
        if !skipped.isEmpty {
            lines.append("\(plural(skipped.count, "clip was", "clips were")) not analyzed, to keep the report quick")
        }
        return lines
    }

    /// Plain lines on what the colour means for grading: log, HDR, camera raw. At most one of each.
    static func colorLines(_ clips: [Clip]) -> [String] {
        var lines: [String] = []
        func byCount(_ labels: [String]) -> [String] {
            var n: [String: Int] = [:]
            var order: [String] = []
            for l in labels {
                if n[l] == nil { order.append(l) }
                n[l, default: 0] += 1
            }
            let ranked: [(name: String, count: Int, first: Int)] = order.enumerated().map { (name: $0.element, count: n[$0.element] ?? 0, first: $0.offset) }
            return ranked.sorted { $0.count != $1.count ? $0.count > $1.count : $0.first < $1.first }.map(\.name)
        }
        func list(_ names: [String]) -> String {
            names.count <= 1 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
        let videos = clips.filter { $0.kind == .video && $0.readable && $0.analyzed && $0.note == nil }

        let logs = byCount(videos.filter { $0.colorInfo.isLog }.compactMap { $0.colorInfo.label })
        if logs.count == 1 {
            lines.append("Shot in \(logs[0]): needs a log-to-Rec.709 transform in grading.")
        } else if logs.count > 1 {
            lines.append("Shot in \(list(Array(logs.prefix(3)))): each needs a log-to-Rec.709 transform in grading.")
        }

        let hdr = byCount(videos.filter { $0.colorInfo.isHDR }.compactMap { $0.colorInfo.transfer })
        if hdr.count == 1 {
            lines.append("\(hdr[0]): an HDR picture. A Rec.709 delivery needs a conversion.")
        } else if hdr.count > 1 {
            lines.append("\(list(hdr)): HDR pictures. A Rec.709 delivery needs a conversion.")
        }

        let raws = byCount(clips.filter { $0.kind == .video }.compactMap { c -> String? in
            c.colorInfo.raw ?? ColorInfo.rawLabel(ext: c.container)
        })
        if !raws.isEmpty {
            lines.append("Camera raw (\(raws.prefix(3).joined(separator: ", "))): colour and gamma are set in grading, not in camera.")
        }
        return lines
    }

    // MARK: - The page

    static func render(input: Input, name: String,
                       files: [(rel: String, size: Int64, hash: String, modified: Date)], clips: [Clip]) -> Data? {
        let s = input.snapshot
        let o = input.options
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else { return nil }
        var box = CGRect(x: 0, y: 0, width: pageW, height: pageH)
        let info: [CFString: Any] = [kCGPDFContextTitle: "\(name) – Offload Report", kCGPDFContextCreator: "Stowmap"]
        guard let ctx = CGContext(consumer: consumer, mediaBox: &box, info as CFDictionary) else { return nil }
        let page = Canvas(ctx)
        let cw = pageW - margin * 2
        let x0 = margin

        // Fonts
        func sys(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { NSFont.systemFont(ofSize: size, weight: weight) }
        func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont { NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight) }
        let mono = NSFont.monospacedSystemFont(ofSize: 6.6, weight: .regular)

        // Facts
        let n = input.destinations.count
        let dead = (0..<n).filter { $0 < s.destDead.count && s.destDead[$0] != nil }
        let clean = s.problems.isEmpty && dead.isEmpty
        let verified = o.verify != .off
        let videos = clips.filter { $0.kind == .video }
        let stills = clips.filter { $0.kind == .still }
        let footageSeconds = videos.compactMap(\.duration).reduce(0, +)
        let date = DateFormatter()
        date.dateStyle = .long
        date.timeStyle = .short
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let versionText = version.map { " " + $0 } ?? ""
        let took = (s.finished ?? input.finished).timeIntervalSince(s.started)

        // Rows for the table: the clips, or every file when there are none.
        var rows: [Row] = []
        let tableTitle = clips.isEmpty ? "Files" : "Clips"
        if clips.isEmpty {
            for f in files.prefix(maxTableRows) {
                let ext = (f.rel as NSString).pathExtension.uppercased()
                rows.append(Row(name: f.rel, start: "", length: "", format: ext, formatMuted: true,
                                size: Fmt.bytes(f.size), hash: shortHash(f.hash)))
            }
        } else {
            for c in clips.prefix(maxTableRows) {
                let (cell, muted) = formatCell(c)
                let fmt = muted ? cell : formatWithSettings(cell, c, width: 224, fontSize: 7)   // camera settings, only if they fit
                rows.append(Row(name: c.name, start: c.timecode ?? "", length: c.duration.map { clockText($0) } ?? "",
                                format: fmt, formatMuted: muted, size: Fmt.bytes(c.size), hash: shortHash(c.hash)))
            }
        }
        let leftOut = (clips.isEmpty ? files.count : clips.count) - rows.count

        // Table columns: name, start, length, format, size, checksum.
        // The format column is wide enough for codec, size, rate and colour ("… · S-Log3 / S-Gamut3.Cine").
        let colW: [CGFloat] = [104, 54, 40, 230, 46, cw - (104 + 54 + 40 + 230 + 46)]
        var colX: [CGFloat] = []
        var cx = x0
        for w in colW { colX.append(cx); cx += w }
        func tableHeader(_ y: CGFloat) -> CGFloat {
            let titles = ["Name", "Start", "Length", "Format", "Size", o.hash.title]
            for (k, t) in titles.enumerated() {
                page.text(t, sys(7, .semibold), Ink.muted, x: colX[k] + (k == 0 ? 0 : 4), y: y, w: colW[k] - 6,
                          align: k == 4 ? .right : .left)
            }
            page.rule(x: x0, y: y + 12, w: cw)
            return y + 15
        }
        func tableRow(_ r: Row, _ y: CGFloat, shaded: Bool) {
            if shaded { page.fill(NSRect(x: x0 - 4, y: y - 1.5, width: cw + 8, height: rowH), Ink.wash, radius: 2) }
            page.text(r.name, sys(7.5, .medium), Ink.text, x: colX[0], y: y, w: colW[0] - 4, truncate: .byTruncatingMiddle)
            page.text(r.start, digits(7.5), Ink.text, x: colX[1] + 4, y: y, w: colW[1] - 6)
            page.text(r.length, digits(7.5), Ink.text, x: colX[2] + 4, y: y, w: colW[2] - 6)
            // A long format line is set a little smaller rather than losing its colour part at the end.
            let fw = colW[3] - 6
            let natural = page.width(r.format, sys(7))
            let fsize: CGFloat = natural > fw ? max(6, 7 * fw / natural) : 7
            page.text(r.format, sys(fsize), r.formatMuted ? Ink.muted : Ink.text, x: colX[3] + 4, y: y + (7 - fsize) / 2 + 0.4, w: fw)
            page.text(r.size, digits(7.5), Ink.text, x: colX[4] + 4, y: y, w: colW[4] - 6, align: .right)
            page.text(r.hash, mono, Ink.secondary, x: colX[5] + 6, y: y + 0.6, w: colW[5] - 6, truncate: .byTruncatingMiddle)
        }
        func footer(_ number: Int, of total: Int) {
            page.rule(x: x0, y: footerTop, w: cw)
            var note = "Stowmap" + versionText + "  ·  " + date.string(from: input.finished)
            if !s.listPaths.isEmpty { note += "  ·  Full checksums are in the MHL and checksum list in each destination." }
            page.text(note, sys(7), Ink.muted, x: x0, y: footerTop + 8, w: cw - 70)
            page.text("Page \(number) of \(total)", digits(7), Ink.muted, x: x0 + cw - 70, y: footerTop + 8, w: 70, align: .right)
        }

        // MARK: page 1
        page.beginPage()
        var y: CGFloat = 38

        // Header: accent rule, label, job name, when.
        page.fill(NSRect(x: x0, y: y, width: 26, height: 3), Ink.accent, radius: 1.5)
        y += 11
        page.text("Offload report", sys(9.5, .semibold), Ink.accentText, x: x0, y: y, w: cw / 2)
        page.text("Stowmap", sys(9.5, .semibold), Ink.muted, x: x0 + cw / 2, y: y, w: cw / 2, align: .right)
        y += 15
        y += page.title(name, x: x0, y: y, w: cw) + 2
        var when = date.string(from: input.finished)
        if took > 0 { when += "  ·  took \(Fmt.duration(took))" }
        if took > 1 && s.copiedBytes > 0 { when += String(format: ", %.0f MB/s", Double(s.copiedBytes) / took / 1_000_000) }
        page.text(when, digits(10), Ink.secondary, x: x0, y: y, w: cw)
        y += 22

        // Status band.
        let goodCount = s.good
        let status: String
        if clean {
            let all = goodCount == 1 ? "1 file" : "All \(plural(goodCount, "file", "files"))"
            status = verified
                ? "\(all) verified on \(plural(n, "destination", "destinations"))."
                : "\(all) copied to \(plural(n, "destination", "destinations")). Verification was off."
        } else if !s.problems.isEmpty {
            status = "\(plural(s.problems.count, "file needs", "files need")) attention. \(Fmt.count(goodCount)) \(verified ? "verified" : "copied")."
        } else {
            status = "\(plural(dead.count, "destination", "destinations")) stopped partway. \(Fmt.count(goodCount)) files \(verified ? "verified" : "copied")."
        }
        let bandH: CGFloat = 32
        page.fill(NSRect(x: x0, y: y, width: cw, height: bandH), clean ? Ink.goodWash : Ink.badWash, radius: 7)
        page.badge(center: CGPoint(x: x0 + 18, y: y + bandH / 2), radius: 7.5, good: clean)
        page.text(status, sys(12, .semibold), clean ? Ink.good : Ink.bad, x: x0 + 34, y: y + 9, w: cw - 46)
        y += bandH + 16

        // Four facts.
        var sourceName = name
        var sourcePath = input.sources.first ?? ""
        if let first = input.sources.first,
           let v = try? URL(fileURLWithPath: first).resourceValues(forKeys: [.volumeNameKey]).volumeName, !v.isEmpty {
            sourceName = v
        }
        if input.sources.count > 1 { sourcePath += " and \(plural(input.sources.count - 1, "more", "more"))" }
        let footageValue = !videos.isEmpty ? plural(videos.count, "clip", "clips")
            : (!stills.isEmpty ? plural(stills.count, "still", "stills") : (clips.isEmpty ? "No clips" : plural(clips.count, "file", "files")))
        let footageSub = footageSeconds > 0 ? "\(longDuration(footageSeconds)) of video"
            : (!stills.isEmpty && !videos.isEmpty ? plural(stills.count, "still", "stills") : "")
        let verifySub: String
        switch o.verify {
        case .destination: verifySub = "Each copy read back and compared"
        case .both: verifySub = "Source and copies read back"
        case .off: verifySub = "Not read back"
        }
        let facts: [(String, String, String)] = [
            ("Source", sourceName, sourcePath),
            ("Files", Fmt.count(s.filesTotal), Fmt.bytes(s.totalBytes)),
            ("Footage", footageValue, footageSub),
            ("Checksum", o.hash.title, verifySub),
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

        // Destinations, each with its own result.
        page.text("Destinations", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw)
        y += 14
        for i in 0..<n {
            let why = i < s.destDead.count ? s.destDead[i] : nil
            let goodHere = i < input.rows.count ? input.rows[i].count : 0
            let problemsHere = s.problems.filter { i < $0.states.count && $0.states[i].isProblem }.count
            let ok = why == nil && problemsHere == 0
            let line: String
            if let why {
                line = "Stopped: \(why)"
            } else if problemsHere > 0 {
                line = "\(Fmt.count(goodHere)) \(verified ? "verified" : "copied"), \(Fmt.count(problemsHere)) need attention"
            } else {
                line = "\(plural(goodHere, "file", "files")) \(verified ? "verified" : "copied")"
            }
            page.badge(center: CGPoint(x: x0 + 5, y: y + 6), radius: 4.5, good: ok)
            let label = i < input.destNames.count ? input.destNames[i] : (input.destinations[i] as NSString).lastPathComponent
            let statusW: CGFloat = 190
            let labelW = min(page.width(label, sys(10, .semibold)), cw - statusW - 140)
            page.text(label, sys(10, .semibold), Ink.text, x: x0 + 16, y: y, w: labelW)
            page.text(input.destinations[i], sys(8.5), Ink.muted, x: x0 + 16 + labelW + 8, y: y + 1.5,
                      w: cw - statusW - labelW - 30, truncate: .byTruncatingMiddle)
            page.text(line, sys(9.5, .medium), ok ? (verified ? Ink.good : Ink.text) : Ink.bad,
                      x: x0 + cw - statusW, y: y + 0.5, w: statusW, align: .right)
            y += 17
        }

        // What needs attention, by name.
        if !s.problems.isEmpty {
            let named = s.problems.prefix(4).map { r -> String in
                let worst = r.states.first(where: { $0.isProblem }) ?? r.worst
                return "\(r.name) (\(problemText(worst)))"
            }
            var line = "Needs attention: " + named.joined(separator: ", ")
            if s.problems.count > 4 { line += ", and \(Fmt.count(s.problems.count - 4)) more" }
            line += ". Nothing was replaced or deleted."
            y += 2
            y += page.text(line, sys(9), Ink.bad, x: x0 + 16, y: y, w: cw - 16, lines: 3) + 6
        }

        y += 6
        page.rule(x: x0, y: y, w: cw)
        y += 12

        // Footage.
        let lines = footageLines(clips)
        if !lines.isEmpty {
            page.text("Footage", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw)
            y += 14
            for (k, line) in lines.prefix(9).enumerated() {
                let aside = line.contains("macOS") || line.contains("analyzed")
                let f = k == 0 ? sys(12.5, .semibold) : sys(10, aside ? .regular : .medium)
                y += page.text(line, f, aside ? Ink.secondary : Ink.text, x: x0, y: y, w: cw, lines: 2) + 3
            }
            var cameras: [String: Int] = [:]
            for c in clips { if let cam = c.camera, !cam.isEmpty { cameras[cam, default: 0] += 1 } }
            if !cameras.isEmpty && cameraLines(clips, limit: 1).isEmpty {
                let names = cameras.sorted { $0.value > $1.value }.prefix(3).map(\.key)
                let list = names.count <= 1 ? names.joined() : names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
                y += page.text("Shot on \(list).", sys(9.5), Ink.secondary, x: x0, y: y, w: cw) + 3
            }
            y += drawCameraLines(page, clips: clips, x: x0, y: y, w: cw, limit: 3)
            y += 8
        }

        // Contact sheet: as many rows as fit while leaving the table room to start.
        let thumbs = clips.filter { $0.thumb != nil }
        let tableReserve: CGFloat = rows.isEmpty ? 0 : 16 + 15 + rowH * 5
        if !thumbs.isEmpty {
            let cols = thumbs.count <= 8 ? 4 : 6
            let gap: CGFloat = 8
            let cellW = (cw - gap * CGFloat(cols - 1)) / CGFloat(cols)
            let imgH = (cellW * 9 / 16).rounded()
            let cellH = imgH + 26 + cameraCaptionExtra(thumbs)
            let lookExtra: CGFloat = LookTransform.reportLine(thumbs.map(\.look)) == nil ? 0 : 9
            let room = footerTop - 12 - y - 16 - lookExtra - tableReserve
            let fitRows = max(0, Int(room / (cellH + 6)))
            let needRows = (thumbs.count + cols - 1) / cols
            let useRows = min(fitRows, needRows)
            if useRows > 0 {
                page.text("Contact sheet", sys(8, .medium), Ink.muted, x: x0, y: y, w: cw / 2)
                if thumbs.count > useRows * cols || clips.count > thumbs.count {
                    page.text("\(useRows * cols < thumbs.count ? useRows * cols : thumbs.count) of \(plural(clips.count, "clip", "clips"))",
                              sys(8), Ink.muted, x: x0 + cw / 2, y: y, w: cw / 2, align: .right)
                }
                y += 14
                // The look the thumbnails were shown with ("Log clips shown with a Rec.709 look"); none for as shot.
                if let look = LookTransform.reportLine(thumbs.map(\.look)) {
                    page.text(look, sys(7.5), Ink.muted, x: x0, y: y - 3, w: cw)
                    y += 9
                }
                for (k, c) in thumbs.prefix(useRows * cols).enumerated() {
                    let col = k % cols, row = k / cols
                    let tx = x0 + CGFloat(col) * (cellW + gap)
                    let ty = y + CGFloat(row) * (cellH + 6)
                    if let img = c.thumb { page.picture(img, in: NSRect(x: tx, y: ty, width: cellW, height: imgH)) }
                    page.text(c.name, sys(7.5, .semibold), Ink.text, x: tx, y: ty + imgH + 4, w: cellW, truncate: .byTruncatingMiddle)
                    var meta: [String] = []
                    if let tc = c.timecode { meta.append(tc) }
                    if let d = c.duration { meta.append(clockText(d)) }
                    if meta.isEmpty && c.width > 0 { meta.append("\(c.width)×\(c.height)") }
                    page.text(meta.joined(separator: "  ·  "), digits(7), Ink.secondary, x: tx, y: ty + imgH + 14, w: cellW)
                    drawCameraCaption(page, c, x: tx, y: ty + imgH + 24, w: cellW)
                }
                y += CGFloat(useRows) * (cellH + 6) + 8
            }
        }

        // Clip table: as many rows as fit on page 1, the rest on the pages after.
        var page1Rows = 0
        var tableTop = y
        if !rows.isEmpty {
            tableTop = y + 16 + 15
            page1Rows = min(rows.count, max(0, Int((footerTop - 10 - tableTop) / rowH)))
        }
        let contTop: CGFloat = 38 + 30 + 15
        let perPage = max(1, Int((footerTop - 10 - contTop) / rowH))
        let rest = rows.count - page1Rows
        let extraLine = leftOut > 0 ? 1 : 0
        let totalPages = 1 + (rest > 0 ? (rest + perPage - 1) / perPage : 0)

        if !rows.isEmpty {
            page.text(tableTitle, sys(8, .medium), Ink.muted, x: x0, y: y, w: cw / 2)
            if rest > 0 {
                page.text("continues on page 2", sys(8), Ink.muted, x: x0 + cw / 2, y: y, w: cw / 2, align: .right)
            }
            y = tableHeader(y + 16)
            for (k, r) in rows.prefix(page1Rows).enumerated() {
                tableRow(r, y, shaded: k % 2 == 1)
                y += rowH
            }
        }
        if leftOut > 0 && rest == 0 && y + rowH < footerTop - 4 {
            page.text("…and \(plural(leftOut, "more file", "more files")). The checksum list has every one.",
                      sys(7.5), Ink.muted, x: x0, y: y + 2, w: cw)
        }
        footer(1, of: totalPages)
        page.endPage()

        // MARK: continuation pages
        var index = page1Rows
        var number = 2
        while index < rows.count {
            page.beginPage()
            var py: CGFloat = 38
            page.text("Offload report  ·  \(name)", sys(8.5, .semibold), Ink.accentText, x: x0, y: py, w: cw)
            py += 14
            page.text("\(tableTitle), continued", sys(13, .semibold), Ink.text, x: x0, y: py, w: cw)
            py = tableHeader(contTop - 15)
            let end = min(rows.count, index + perPage)
            for (k, r) in rows[index..<end].enumerated() {
                tableRow(r, py, shaded: k % 2 == 1)
                py += rowH
            }
            index = end
            if index >= rows.count && extraLine > 0 && py + rowH < footerTop - 4 {
                page.text("…and \(plural(leftOut, "more file", "more files")). The checksum list has every one.",
                          sys(7.5), Ink.muted, x: x0, y: py + 2, w: cw)
            }
            footer(number, of: totalPages)
            page.endPage()
            number += 1
        }

        ctx.closePDF()
        return data as Data
    }
}
