import Foundation

// Camera card detection for offload presets: a card is recognised by the folders its camera writes
// at the root. Best effort; anything unrecognised is just "a drive".

enum CardType: String, Codable, CaseIterable, Identifiable, Sendable {
    case sonyXAVC, sonyXDCAM, canonCinema, panasonic, avchd, blackmagic, red, arri, atomos, dji, gopro, dcim
    var id: String { rawValue }

    /// "Sony card (XAVC)"
    var label: String {
        switch self {
        case .sonyXAVC: return "Sony card (XAVC)"
        case .sonyXDCAM: return "Sony card (XDCAM)"
        case .canonCinema: return "Canon Cinema EOS card"
        case .panasonic: return "Panasonic card"
        case .avchd: return "AVCHD card"
        case .blackmagic: return "Blackmagic card (BRAW)"
        case .red: return "RED card (R3D)"
        case .arri: return "ARRI card"
        case .atomos: return "Atomos drive"
        case .dji: return "DJI card"
        case .gopro: return "GoPro card"
        case .dcim: return "Camera card (DCIM)"
        }
    }

    /// The short word used in sentences: "Sony card A007 plugged in."
    var brand: String {
        switch self {
        case .sonyXAVC, .sonyXDCAM: return "Sony"
        case .canonCinema: return "Canon"
        case .panasonic: return "Panasonic"
        case .avchd: return "AVCHD"
        case .blackmagic: return "Blackmagic"
        case .red: return "RED"
        case .arri: return "ARRI"
        case .atomos: return "Atomos"
        case .dji: return "DJI"
        case .gopro: return "GoPro"
        case .dcim: return "Camera"
        }
    }

    /// "Sony card", "Atomos drive"
    var noun: String { self == .atomos ? "\(brand) drive" : "\(brand) card" }
}

enum CardDetect {
    /// Names in a folder (no dot-files), or [] when it can't be read.
    private static func names(_ path: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).filter { !$0.hasPrefix(".") }
    }

    /// The entry in `names` matching `name` regardless of case.
    private static func find(_ name: String, in names: [String]) -> String? {
        names.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    private static func isDir(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }

    private static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }

    /// ARRI clip names look like "A001C003_220101_R1AB.mxf" (camera letter, reel, clip).
    static func looksLikeARRIClip(_ name: String) -> Bool {
        let chars = Array(name.uppercased())
        guard chars.count >= 9 else { return false }
        let digits = { (r: Range<Int>) in r.allSatisfy { chars[$0].isASCII && chars[$0].isNumber } }
        return chars[0].isLetter && digits(1..<4) && chars[4] == "C" && digits(5..<8) && chars[8] == "_"
    }

    /// What kind of camera card the folder at `root` (a volume root) looks like, or nil.
    static func detect(root: String) -> CardType? {
        let top = names(root)
        guard !top.isEmpty else { return nil }

        if let priv = find("PRIVATE", in: top), isDir(root + "/" + priv) {
            let inner = names(root + "/" + priv)
            if find("M4ROOT", in: inner) != nil { return .sonyXAVC }
            if find("XDROOT", in: inner) != nil { return .sonyXDCAM }
            if find("PANA_GRP", in: inner) != nil { return .panasonic }
            if find("AVCHD", in: inner) != nil { return .avchd }
        }
        if find("XDROOT", in: top) != nil { return .sonyXDCAM }
        if let contents = find("CONTENTS", in: top), isDir(root + "/" + contents) {
            let inner = names(root + "/" + contents)
            if inner.contains(where: { $0.uppercased().hasPrefix("CLIPS") }) { return .canonCinema }
            // Panasonic P2: CONTENTS/VIDEO, CONTENTS/CLIP
            if find("VIDEO", in: inner) != nil && find("CLIP", in: inner) != nil { return .panasonic }
        }
        if find("AVCHD", in: top) != nil { return .avchd }

        // RED: reel folders "A001_C001_0101AB.RDM" holding ".RDC" clip folders of R3D files.
        if top.contains(where: { ["rdm", "rdc", "r3d"].contains(ext($0)) }) { return .red }

        // Blackmagic writes .braw files at the root (or in a folder per day on some models).
        if top.contains(where: { ext($0) == "braw" }) { return .blackmagic }
        if let braw = find("BRAW", in: top), isDir(root + "/" + braw) { return .blackmagic }

        // ARRI: .ari frames, or ARRI-named MXF/MOV clips at the root or one folder down.
        var second: [String] = []
        for n in top.prefix(40) where isDir(root + "/" + n) {
            second += names(root + "/" + n).prefix(200)
        }
        let shallow = top + second
        if shallow.contains(where: { ext($0) == "ari" }) { return .arri }
        if shallow.contains(where: { ["mxf", "mov"].contains(ext($0)) && looksLikeARRIClip($0) }) { return .arri }
        if top.contains(where: { looksLikeARRIClip($0) && isDir(root + "/" + $0) }) {
            // Reel folders like "A001R1AB" are not clip-shaped; clip folders are. Either way it's ARRI.
            return .arri
        }

        // Atomos recorders name their files and folders after themselves.
        if shallow.contains(where: { $0.uppercased().hasPrefix("ATOMOS") }) { return .atomos }

        if let dcim = find("DCIM", in: top), isDir(root + "/" + dcim) {
            let folders = names(root + "/" + dcim)
            var files: [String] = []
            for f in folders.prefix(20) where isDir(root + "/" + dcim + "/" + f) {
                files += names(root + "/" + dcim + "/" + f).prefix(50)
            }
            let upperFolders = folders.map { $0.uppercased() }
            let upperFiles = files.map { $0.uppercased() }
            // DJI: "DCIM/DJI_001" (newer drones) or "DCIM/100MEDIA/DJI_0001.MP4".
            if upperFolders.contains(where: { $0.hasPrefix("DJI_") }) || upperFiles.contains(where: { $0.hasPrefix("DJI_") }) {
                return .dji
            }
            let goproFile = upperFiles.contains { f in
                (f.hasPrefix("GX") || f.hasPrefix("GH") || f.hasPrefix("GOPR") || f.hasPrefix("GP"))
                    && ["MP4", "LRV", "THM", "JPG", "GPR"].contains((f as NSString).pathExtension)
            }
            if upperFolders.contains(where: { $0.hasSuffix("GOPRO") }) || goproFile { return .gopro }
            if find("MISC", in: top) != nil && find("Get_started_with_GoPro.url", in: top) != nil { return .gopro }
            return .dcim
        }
        return nil
    }

    /// Only removable or external physical drives can be cards: never the startup disk, an
    /// internal volume, a disk image's parent or a network share.
    static func isCardVolume(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard path != "/", path.hasPrefix("/Volumes/") else { return false }
        let keys: Set<URLResourceKey> = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey,
                                         .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        guard let rv = try? url.resourceValues(forKeys: keys) else { return false }
        if rv.volumeIsLocal == false || rv.volumeIsRootFileSystem == true { return false }
        return rv.volumeIsRemovable == true || rv.volumeIsEjectable == true || rv.volumeIsInternal == false
    }
}
