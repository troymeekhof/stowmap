import Foundation
import AppKit

// Camera metadata in the offload and integrity reports: kept apart from the main drawing code so each piece
// is one call in OffloadReportPDF.swift / IntegrityReport.swift.
//  - Footage summary: one "Camera:" line per body (model · serial · lenses · ISO/EI range · shutter · WB range).
//  - Contact sheet: a small settings line under each caption ("EI 800 · 180° · 5600K · 35mm T2").
//  - Clip table: the settings go on the end of the Format cell only when the whole cell still fits at its normal
//    size, so page 1 keeps its rows and type size.

extension OffloadReport {
    static func cameraLines(_ clips: [Clip], limit: Int) -> [String] {
        CameraMeta.bodyLines(clips.compactMap(\.cameraInfo), limit: limit)
    }

    /// Draws the per-body camera lines; returns the height used.
    @discardableResult
    static func drawCameraLines(_ page: Canvas, clips: [Clip], x: CGFloat, y: CGFloat, w: CGFloat, limit: Int) -> CGFloat {
        var h: CGFloat = 0
        for line in cameraLines(clips, limit: limit) {
            let text: String = line.hasPrefix("and ") ? "And " + String(line.dropFirst(4)) + "." : "Camera: " + line
            h += page.text(text, NSFont.systemFont(ofSize: 9.5), Ink.secondary, x: x, y: y + h, w: w) + 3
        }
        return h
    }

    /// Extra caption height on the contact sheet when any pictured clip has settings to show.
    static func cameraCaptionExtra(_ clips: [Clip]) -> CGFloat {
        clips.contains(where: { $0.thumb != nil && $0.cameraInfo?.settingsLine != nil }) ? 9 : 0
    }

    /// The settings line under a contact-sheet caption (drawn at the top of the extra space).
    static func drawCameraCaption(_ page: Canvas, _ c: Clip, x: CGFloat, y: CGFloat, w: CGFloat) {
        guard let s = c.cameraInfo?.settingsLine else { return }
        page.text(s, NSFont.monospacedDigitSystemFont(ofSize: 6.5, weight: .regular), Ink.muted, x: x, y: y, w: w)
    }

    /// The Format cell with the clip's settings on the end, only when it all fits in `width` at `fontSize`;
    /// tries the full settings, then exposure and shutter alone, else leaves the cell as it was.
    static func formatWithSettings(_ format: String, _ c: Clip, width: CGFloat, fontSize: CGFloat) -> String {
        guard let info = c.cameraInfo else { return format }
        let font = NSFont.systemFont(ofSize: fontSize)
        for extra in [info.settingsLine, info.shortSettingsLine].compactMap({ $0 }) {
            let s = format + " · " + extra
            if ceil((s as NSString).size(withAttributes: [.font: font]).width) <= width { return s }
        }
        return format
    }
}
