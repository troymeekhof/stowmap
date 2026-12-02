import Foundation

/// "Add to the front of every file name" for Copy & Verify (e.g. "A001_" so two cards' C0001.MP4 don't collide).
/// Applies to file names only, at every depth; folder names are kept. The engine maps each planned path
/// through `apply` once, so the destination path, conflict check, verification and checksum lists all agree.
enum NamePrefix {
    /// What can go in a file name: no "/" or ":" (both are path separators somewhere on macOS),
    /// no line breaks or control characters, no leading spaces. Empty means "keep names".
    static func clean(_ raw: String) -> String {
        var s = ""
        for ch in raw.unicodeScalars {
            if ch == "/" || ch == ":" { continue }
            if CharacterSet.controlCharacters.contains(ch) || CharacterSet.newlines.contains(ch) { continue }
            s.unicodeScalars.append(ch)
        }
        while s.first == " " { s.removeFirst() }
        return s
    }

    /// `rel` with the prefix added to its last component. Hidden files (".something") and names that
    /// already start with the prefix are left as they are.
    static func apply(_ prefix: String, to rel: String) -> String {
        guard !prefix.isEmpty else { return rel }
        let name = (rel as NSString).lastPathComponent
        guard !name.isEmpty, !name.hasPrefix("."), !name.hasPrefix(prefix) else { return rel }
        let dir = (rel as NSString).deletingLastPathComponent
        return dir.isEmpty ? prefix + name : dir + "/" + prefix + name
    }

    /// Typical in-camera clip and photo names, which repeat from card to card.
    private static let cameraPattern: NSRegularExpression? = try? NSRegularExpression(
        pattern: "^(C\\d{4}|DJI_\\d{4}|G[HXL]\\d{6}|GOPR\\d{4}|[A-Z]\\d{3}C\\d{3}|MVI_\\d{4}|IMG_\\d{4}|_?DSC\\d{4,5}|PRIV\\d{4}|CLIP\\d{4})",
        options: [.caseInsensitive])

    static func looksLikeCameraName(_ name: String) -> Bool {
        guard let re = cameraPattern else { return false }
        return re.firstMatch(in: name, options: [], range: NSRange(name.startIndex..., in: name)) != nil
    }

    /// The first camera-named file that would land on a file already in one of the destinations, if any.
    /// Cheap: at most `limit` lookups. Blocking; call off the main thread.
    static func firstCollision(rels: [String], destinations: [String], limit: Int = 2000) -> (name: String, dest: String)? {
        var looked = 0
        for rel in rels {
            let name = (rel as NSString).lastPathComponent
            guard looksLikeCameraName(name) else { continue }
            for d in destinations {
                looked += 1
                if looked > limit { return nil }
                var st = stat()
                if lstat(TransferEngine.join(d, rel), &st) == 0 { return (name, d) }
            }
        }
        return nil
    }
}
