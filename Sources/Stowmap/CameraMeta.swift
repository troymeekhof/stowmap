import Foundation
import AVFoundation
import ImageIO

// Camera metadata: body, lens and exposure settings for a clip or still, read from what the camera itself
// wrote. Only what a file or sidecar states is used; nothing is inferred from looks, sizes or codecs.
//
// Sources, strongest first (the first source to give a field wins):
//  1. Sidecar XML the camera writes beside the clip:
//     - Sony "<clip>M01.XML" (NonRealTimeMeta; FX3/FX6/FX9/FX30/FS7/Venice/Burano/A7S): Device manufacturer /
//       modelName / serialNo, Lens modelName, CreationDate, VideoFrame captureFps / formatFps / videoCodec, and
//       the AcquisitionRecord Group items (CameraUnitMetadataSet / LensUnitMetadataSet, SMPTE RDD 18 names:
//       ISOSensitivity, ExposureIndexOfPhotoMeter, ShutterSpeed_Angle / _Time, WhiteBalance, IrisFNumber /
//       IrisTNumber, LensZoomActualFocalLength, LensZoom35mmStillCameraEquivalent, LensAttributes,
//       NeutralDensityFilterWheelSetting, FocusPositionFromImagePlane, ImageSensorReadoutMode). Most bodies only
//       write the gamma/gamut items there (the per-frame values live in the essence KLV, which isn't read).
//     - "<clip>.XML" with the same name (Canon Cinema EOS XF-AVC / XF-HEVC clips, Cinema RAW Light): read with
//       the same reader. NonRealTimeMeta-shaped files get the Sony attribute mapping; anything else only
//       contributes elements whose names are in the key table below.
//     - Panasonic P2: CONTENTS/VIDEO/<clip>.MXF → CONTENTS/CLIP/<clip>.XML (ClipContent: ClipName, Device
//       Manufacturer / ModelName / SerialNo., Shooter, StartDate / CreationDate, Location), via the key table.
//  2. Movie metadata through AVFoundation (common keys, QuickTime mdta keys, QuickTime/ISO user data, iTunes):
//     every short text item, keyed by name and matched case-insensitively against `aliases`, so com.arri.camera.*,
//     com.blackmagic-design.camera.*, com.apple.quicktime.* (iPhone), Panasonic/Nikon/Fujifilm/Z CAM/DJI keys
//     that use these words all land in the same fields, and any vendor still yields make/model/date/GPS through
//     the common keys (©mak, ©mod, ©swr, ©day, ©xyz). GoPro: firmware from the udta "FIRM" atom only.
//  3. DJI "<clip>.SRT" telemetry: the first entry's bracketed values (iso, shutter, fnum, ct, focal_len,
//     latitude, longitude / longtitude, abs_alt) and its date line.
//  4. Blackmagic "<clip>.sidecar" JSON (BRAW clip/decode settings), flattened and run through the key table.
//  5. Names the camera gave the clip: a RED clip folder "A001_C001_0101AB.RDC" (make RED, reel A001), and the
//     "A001C001_YYMMDD…" (ARRI, Canon, Sony Venice) and Blackmagic "A001_MMDDhhmm_C001" clip names (reel A001).
//  Stills (JPEG, HEIC, DNG, camera raw): ImageIO's TIFF / EXIF / EXIF aux / GPS / DNG properties.
//
// Not read, on purpose: R3D, BRAW, ARRIRAW (.ari/.arx), Canon .CRM, Nikon N-RAW binary headers and Venice
// X-OCN / MXF descriptive KLV (proprietary or not documented well enough to parse without guessing); GoPro
// GPMF telemetry (binary, model lives there); Atomos recordings (they carry no camera settings).

struct CameraInfo: Codable, Equatable {
    var make: String?
    var model: String?
    var serial: String?
    var firmware: String?
    var cameraIndex: String?        // camera letter, e.g. "A"
    var reel: String?               // reel / roll, e.g. "A001"
    var clipName: String?
    var scene: String?
    var take: String?
    var iso: Int?                   // ISO the camera reports
    var ei: Int?                    // exposure index (cinema cameras rate log/raw in EI)
    var shutterAngle: Double?       // degrees
    var shutterSpeed: String?       // "1/50"
    var whiteBalance: Int?          // Kelvin
    var tint: Double?
    var nd: String?                 // as the camera writes it ("1/4", "0.6")
    var lens: String?
    var focalLength: Double?        // mm
    var focalLength35: Double?      // mm, 35 mm equivalent
    var iris: String?               // "T2", "f/2.8", or a bare "2.8" when the source doesn't say which
    var focusDistance: String?      // as written; units are the camera's
    var sensorMode: String?
    var sensorFps: Double?
    var projectFps: Double?
    var recordFormat: String?
    var look: String?               // look / LUT name
    var latitude: Double?
    var longitude: Double?
    var altitude: Double?
    var captureDate: Date?
    var operatorName: String?
    var project: String?
    var notes: String?

    var isEmpty: Bool { self == CameraInfo() }

    /// True when the sensor ran at a different rate than the project (slow / fast motion).
    var offSpeed: Bool? {
        guard let s = sensorFps, let p = projectFps, s > 0, p > 0 else { return nil }
        return abs(s - p) > 0.05
    }

    /// "Sony ILME-FX6V", "Canon EOS C70", "ALEXA 35" — make's first word only when the model doesn't start with it.
    var bodyName: String? {
        guard let md = model, !md.isEmpty else { return make }
        let first = (make ?? "").split(separator: " ").first.map(String.init) ?? ""
        if first.isEmpty || md.lowercased().hasPrefix(first.lowercased()) { return md }
        return "\(first) \(md)"
    }

    var exposureText: String? {
        if let e = ei { return "EI \(e)" }
        if let i = iso { return "ISO \(i)" }
        return nil
    }

    var shutterText: String? {
        if let a = shutterAngle { return CameraMeta.trim(a, 1) + "°" }
        return shutterSpeed
    }

    var whiteBalanceText: String? { whiteBalance.map { "\($0)K" } }

    /// "35mm T2", "24mm f/2.8", "iris 2.8".
    var lensText: String? {
        var parts: [String] = []
        if let f = focalLength { parts.append(CameraMeta.trim(f, 1) + "mm") }
        else if let f = focalLength35 { parts.append(CameraMeta.trim(f, 0) + "mm eq.") }
        if let i = iris { parts.append(i.first?.isNumber == true ? "iris " + i : i) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Compact settings for a caption: "EI 800 · 180° · 5600K · 35mm T2". Nil when nothing is known.
    var settingsLine: String? {
        let parts = [exposureText, shutterText, whiteBalanceText, lensText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Exposure and shutter only, for tight spaces.
    var shortSettingsLine: String? {
        let parts = [exposureText, shutterText].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Every known field as (label, value), in a fixed order: the shape an ALE / CSV export can use as columns.
    var fields: [(String, String)] {
        var out: [(String, String)] = []
        func add(_ label: String, _ value: String?) { if let v = value, !v.isEmpty { out.append((label, v)) } }
        add("Camera", bodyName)
        add("Make", make)
        add("Model", model)
        add("Serial", serial)
        add("Firmware", firmware)
        add("Camera letter", cameraIndex)
        add("Reel", reel)
        add("Clip", clipName)
        add("Scene", scene)
        add("Take", take)
        add("EI", ei.map { String($0) })
        add("ISO", iso.map { String($0) })
        add("Shutter angle", shutterAngle.map { CameraMeta.trim($0, 1) + "°" })
        add("Shutter speed", shutterSpeed)
        add("White balance", whiteBalanceText)
        add("Tint", tint.map { CameraMeta.trim($0, 1) })
        add("ND", nd)
        add("Lens", lens)
        add("Focal length", focalLength.map { CameraMeta.trim($0, 1) + " mm" })
        add("Focal length (35 mm eq.)", focalLength35.map { CameraMeta.trim($0, 0) + " mm" })
        add("Iris", iris)
        add("Focus distance", focusDistance)
        add("Sensor mode", sensorMode)
        add("Sensor fps", sensorFps.map { CameraMeta.trim($0, 3) })
        add("Project fps", projectFps.map { CameraMeta.trim($0, 3) })
        add("Off-speed", offSpeed == true ? "Yes" : nil)
        add("Record format", recordFormat)
        add("Look", look)
        if let la = latitude, let lo = longitude {
            add("Location", String(format: "%.5f, %.5f", la, lo) + (altitude.map { String(format: ", %.0f m", $0) } ?? ""))
        }
        if let d = captureDate {
            let f = ISO8601DateFormatter()
            f.timeZone = TimeZone.current
            add("Captured", f.string(from: d))
        }
        add("Operator", operatorName)
        add("Project", project)
        add("Notes", notes)
        return out
    }

    /// Fills every field that is still empty from `other`.
    mutating func merge(_ o: CameraInfo) {
        func f<T>(_ a: inout T?, _ b: T?) { if a == nil { a = b } }
        f(&make, o.make); f(&model, o.model); f(&serial, o.serial); f(&firmware, o.firmware)
        f(&cameraIndex, o.cameraIndex); f(&reel, o.reel); f(&clipName, o.clipName); f(&scene, o.scene); f(&take, o.take)
        f(&iso, o.iso); f(&ei, o.ei)
        if shutterAngle == nil && shutterSpeed == nil { shutterAngle = o.shutterAngle; shutterSpeed = o.shutterSpeed }
        f(&whiteBalance, o.whiteBalance); f(&tint, o.tint); f(&nd, o.nd)
        f(&lens, o.lens); f(&focalLength, o.focalLength); f(&focalLength35, o.focalLength35); f(&iris, o.iris)
        f(&focusDistance, o.focusDistance); f(&sensorMode, o.sensorMode)
        f(&sensorFps, o.sensorFps); f(&projectFps, o.projectFps); f(&recordFormat, o.recordFormat); f(&look, o.look)
        if latitude == nil && longitude == nil { latitude = o.latitude; longitude = o.longitude; altitude = o.altitude }
        f(&captureDate, o.captureDate); f(&operatorName, o.operatorName); f(&project, o.project); f(&notes, o.notes)
    }
}

enum CameraMeta {
    // MARK: - Reading a file

    /// Everything the file and its sidecars reliably say about the camera. Blocking; small reads only
    /// (sidecars up to 1 MB, the head of an SRT). `avAsset` saves opening a movie twice; nil opens it here.
    static func read(path: String, avAsset: AVAsset?) -> CameraInfo {
        let ext = (path as NSString).pathExtension.lowercased()
        var info = CameraInfo()
        if OffloadReport.stillExts.contains(ext) {
            info.merge(still(path))
            return info
        }
        for xml in sidecarXMLPaths(path) {
            if let d = whole(xml, limit: 1_000_000) { info.merge(fromXML(d)) }
        }
        var asset = avAsset
        if asset == nil && OffloadReport.videoExts.contains(ext) && !OffloadReport.opaqueExts.contains(ext) {
            asset = AVURLAsset(url: URL(fileURLWithPath: path))
        }
        if let a = asset { info.merge(fromPairs(metadataPairs(a))) }
        let stem = (path as NSString).deletingPathExtension
        for srt in [stem + ".SRT", stem + ".srt"] {
            if let d = head(srt, max: 16_384) { info.merge(dji(srt: String(decoding: d, as: UTF8.self))); break }
        }
        if let d = whole(stem + ".sidecar", limit: 1_000_000) { info.merge(blackmagicSidecar(d)) }
        info.merge(fromFileName(path))
        return info
    }

    /// The camera's XML sidecars for a clip, Sony first.
    static func sidecarXMLPaths(_ path: String) -> [String] {
        let fm = FileManager.default
        let stem = (path as NSString).deletingPathExtension
        let dir = (path as NSString).deletingLastPathComponent
        let base = (stem as NSString).lastPathComponent
        var out: [String] = []
        func first(_ names: [String]) { if let p = names.first(where: { fm.fileExists(atPath: $0) }) { out.append(p) } }
        first([stem + "M01.XML", stem + "M01.xml"])
        first([stem + ".XML", stem + ".xml"])
        if (dir as NSString).lastPathComponent.uppercased() == "VIDEO" {
            let clipDir = ((dir as NSString).deletingLastPathComponent as NSString).appendingPathComponent("CLIP")
            first([clipDir + "/" + base + ".XML", clipDir + "/" + base + ".xml"])
        }
        return out
    }

    private static func whole(_ path: String, limit: Int) -> Data? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: path),
              let n = (a[.size] as? NSNumber)?.intValue, n > 0, n <= limit else { return nil }
        return FileManager.default.contents(atPath: path)
    }

    private static func head(_ path: String, max: Int) -> Data? {
        guard let h = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: max), !d.isEmpty else { return nil }
        return d
    }

    // MARK: - Movie metadata

    /// Short text metadata in a movie as (key, value): common keys first ("common/make"), then every format's
    /// items by identifier ("mdta/com.arri.camera.ReelName", "udta/%A9mak").
    static func metadataPairs(_ asset: AVAsset) -> [(key: String, value: String)] {
        var out: [(key: String, value: String)] = []
        for item in asset.commonMetadata {
            guard let k = item.commonKey?.rawValue, let v = itemValue(item) else { continue }
            out.append((key: "common/" + k, value: v))
        }
        for format in asset.availableMetadataFormats {
            for item in asset.metadata(forFormat: format) {
                guard let v = itemValue(item) else { continue }
                var key = item.identifier?.rawValue ?? ""
                if key.isEmpty {
                    if let s = item.key as? String { key = s }
                    else if let n = item.key as? NSNumber { key = OffloadReport.fourCC(n.uint32Value) }
                }
                if !key.isEmpty { out.append((key: key, value: v)) }
                if out.count > 400 { return out }
            }
        }
        return out
    }

    private static func itemValue(_ item: AVMetadataItem) -> String? {
        if let s = item.stringValue { return s.count <= 200 ? s : nil }
        if let n = item.numberValue { return n.stringValue }
        // Plain ASCII atoms without a type (GoPro's FIRM).
        if let d = item.dataValue, d.count > 0, d.count <= 64 {
            let bytes = [UInt8](d).filter { $0 != 0 }
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }) else { return nil }
            return String(bytes: bytes, encoding: .ascii)
        }
        return nil
    }

    // MARK: - Key table

    enum Field {
        case make, model, serial, firmware, software, cameraIndex, reel, clipName, scene, take
        case iso, ei, angle, speed, shutterAny, kelvin, tint, nd
        case lens, focal, focal35, tStop, fStop, irisAny, focus
        case sensorMode, sensorFps, projectFps, recordFormat, look
        case date, gps, latitude, longitude, altitude
        case operatorName, project, notes, ignore
    }

    /// (squashed name, field, exact). Exact names must be the key's whole last component ("iso" in
    /// "com.blackmagic-design.camera.iso"); the others match the end of the whole squashed key
    /// ("comapplequicktimecamerafocallength35mmequivalent" ends in "focallength35mmequivalent").
    /// Order matters: the first match wins, so lens and 35 mm names come before the plain ones.
    static let aliases: [(String, Field, Bool)] = [
        // Lens things that would otherwise read as the body's.
        ("lensserialnumber", .ignore, false), ("lensserialno", .ignore, false), ("lensserial", .ignore, false),
        ("lensfirmware", .ignore, false), ("maxaperture", .ignore, false), ("lensmanufacturer", .ignore, false), ("lensmake", .ignore, false),
        ("lensmodelname", .lens, false), ("lensmodel", .lens, false), ("lenstype", .lens, false),
        ("lensname", .lens, false), ("lensattributes", .lens, false), ("lens", .lens, true),
        ("focallength35mmequivalent", .focal35, false), ("focallengthin35mmfilm", .focal35, false),
        ("focallenin35mmfilm", .focal35, false), ("lenszoom35mmstillcameraequivalent", .focal35, false),
        ("focallength35mm", .focal35, false),
        ("lenszoomactualfocallength", .focal, false), ("focallength", .focal, false), ("focallen", .focal, false),
        ("iristnumber", .tStop, false), ("tstop", .tStop, false),
        ("irisfnumber", .fStop, false), ("fnumber", .fStop, false), ("fstop", .fStop, false), ("aperture", .fStop, false),
        ("lensiris", .irisAny, false), ("iris", .irisAny, true),
        ("focuspositionfromimageplane", .focus, false), ("focusdistance", .focus, false), ("distance", .focus, true),
        // Body.
        ("cameramanufacturer", .make, false), ("manufacturer", .make, false), ("cameramake", .make, false), ("make", .make, true),
        ("cameramodelname", .model, false), ("cameramodel", .model, false), ("modelname", .model, false),
        ("cameratype", .model, false), ("model", .model, true),
        ("cameraserialnumber", .serial, false), ("bodyserialnumber", .serial, false), ("serialnumber", .serial, false),
        ("serialno", .serial, false), ("serial", .serial, true),
        ("firmwareversion", .firmware, false), ("firmware", .firmware, false),
        ("softwareversion", .software, false), ("software", .software, false),
        ("cameraindex", .cameraIndex, false), ("cameraletter", .cameraIndex, false), ("cameraid", .cameraIndex, false),
        // Slate.
        ("reelname", .reel, false), ("reelnumber", .reel, false), ("reel", .reel, true),
        ("clipname", .clipName, false),
        ("scenename", .scene, false), ("scenenumber", .scene, false), ("scene", .scene, true),
        ("takename", .take, false), ("takenumber", .take, false), ("take", .take, true),
        // Exposure.
        ("exposureindexasa", .ei, false), ("exposureindexofphotometer", .ei, false), ("exposureindex", .ei, false),
        ("isosensitivity", .iso, false), ("isospeedratings", .iso, false), ("isospeed", .iso, false), ("iso", .iso, true),
        ("shutterspeedangle", .angle, false), ("shutterangle", .angle, false),
        ("shutterspeedtime", .speed, false), ("shutterspeed", .speed, false), ("exposuretime", .speed, false),
        ("shuttervalue", .shutterAny, false), ("shutter", .shutterAny, false),
        ("whitebalancetint", .tint, false), ("whitebalancecc", .tint, false), ("tint", .tint, true),
        ("whitebalancekelvin", .kelvin, false), ("whitebalancecolortemperature", .kelvin, false),
        ("colortemperature", .kelvin, false), ("colourtemperature", .kelvin, false), ("kelvin", .kelvin, false),
        ("whitebalance", .kelvin, false),
        ("ndfilterdensity", .nd, false), ("neutraldensityfilterwheelsetting", .nd, false),
        ("ndfilterwheelsetting", .nd, false), ("ndfilter", .nd, false), ("nd", .nd, true),
        // Recording.
        ("imagesensorreadoutmode", .sensorMode, false), ("sensorreadoutmode", .sensorMode, false),
        ("sensormode", .sensorMode, false), ("sensorwindow", .sensorMode, false),
        ("sensorfps", .sensorFps, false), ("sensorframerate", .sensorFps, false), ("sensorrate", .sensorFps, false),
        ("capturefps", .sensorFps, false),
        ("projectfps", .projectFps, false), ("projectframerate", .projectFps, false), ("projectrate", .projectFps, false),
        ("recordformat", .recordFormat, false), ("recordingformat", .recordFormat, false),
        ("lookname", .look, false), ("lutname", .look, false), ("lutfile", .look, false), ("look", .look, true), ("lut", .look, true),
        // When and where.
        ("creationdate", .date, false), ("datetimeoriginal", .date, false), ("capturedate", .date, false),
        ("recordeddate", .date, false), ("recordingdate", .date, false), ("startdate", .date, false),
        ("iso6709", .gps, false), ("location", .gps, true),
        ("latitude", .latitude, false), ("longitude", .longitude, false), ("longtitude", .longitude, false),
        ("altitude", .altitude, false),
        // People and notes.
        ("cameraoperator", .operatorName, false), ("operator", .operatorName, false), ("shooter", .operatorName, false),
        ("cinematographer", .operatorName, false),
        ("projectname", .project, false), ("productionname", .project, false), ("production", .project, true),
        ("project", .project, true),
        ("clipnotes", .notes, false), ("notes", .notes, true),
    ]

    /// QuickTime user-data atoms by four-character code.
    static let fourCCKeys: [String: String] = ["©mak": "make", "©mod": "model", "©swr": "software", "©day": "creationdate",
                                               "©xyz": "iso6709", "FIRM": "firmware"]

    /// A vendor's reverse-DNS key space names the camera maker (com.apple.quicktime.* doesn't: any QuickTime writer uses it).
    static let vendorSpaces: [(String, String)] = [
        ("com.arri.", "ARRI"), ("com.blackmagic-design.", "Blackmagic Design"), ("com.red.", "RED"),
        ("com.panasonic.", "Panasonic"), ("com.sony.", "Sony"), ("com.canon.", "Canon"), ("com.dji.", "DJI"),
        ("com.fujifilm.", "Fujifilm"), ("com.nikon.", "Nikon"), ("com.gopro.", "GoPro"),
    ]

    /// "mdta/com.arri.camera.ReelName" → "com.arri.camera.ReelName"; "udta/%A9mak" → "make".
    static func normalizedKey(_ raw: String) -> String {
        var k = raw
        if let slash = k.firstIndex(of: "/") {
            let space = k[k.startIndex..<slash]
            if space.count <= 6 && !space.contains(".") { k = String(k[k.index(after: slash)...]) }
        }
        k = k.replacingOccurrences(of: "%A9", with: "©").replacingOccurrences(of: "%a9", with: "©")
        k = k.removingPercentEncoding ?? k
        return fourCCKeys[k] ?? k
    }

    static func field(for key: String) -> Field? {
        let full = OffloadReport.ColorInfo.squash(key)
        let last = OffloadReport.ColorInfo.squash(key.split(whereSeparator: { $0 == "." || $0 == "/" || $0 == ":" }).last.map(String.init) ?? key)
        for (alias, field, exact) in aliases {
            if exact ? last == alias : full.hasSuffix(alias) { return field }
        }
        return nil
    }

    static func fromKeys(_ map: [String: String]) -> CameraInfo {
        fromPairs(map.keys.sorted().map { (key: $0, value: map[$0] ?? "") })
    }

    /// Maps metadata keys to fields; the first key to give a field a usable value wins.
    static func fromPairs(_ pairs: [(key: String, value: String)]) -> CameraInfo {
        var info = CameraInfo()
        var vendors = Set<String>()
        var firmwareFromSoftware = false
        for (rawKey, rawValue) in pairs {
            let key = normalizedKey(rawKey)
            guard let value = clean(rawValue), let f = field(for: key) else { continue }
            let hadFirmware = info.firmware != nil
            if apply(f, value, to: &info) {
                let lower = key.lowercased()
                if let v = vendorSpaces.first(where: { lower.hasPrefix($0.0) }) { vendors.insert(v.1) }
                if f == .software && !hadFirmware && info.firmware != nil { firmwareFromSoftware = true }
            }
        }
        if info.make == nil && vendors.count == 1 { info.make = vendors.first }
        // "Software" alone, with no camera named, is usually the app that wrote the file, not a camera's firmware.
        if firmwareFromSoftware && info.make == nil && info.model == nil { info.firmware = nil }
        return info
    }

    /// Sets the field when the value is usable. Returns whether it was.
    @discardableResult
    static func apply(_ f: Field, _ value: String, to info: inout CameraInfo) -> Bool {
        func set<T>(_ a: inout T?, _ v: T?) -> Bool {
            guard let v else { return false }
            if a == nil { a = v }
            return true
        }
        let notNumeric = number(value) == nil || value.contains(where: { $0.isLetter })
        switch f {
        case .ignore: return false
        case .make: return set(&info.make, value)
        case .model: return set(&info.model, value)
        case .serial: return set(&info.serial, value)
        case .firmware, .software: return set(&info.firmware, value)
        case .cameraIndex: return set(&info.cameraIndex, value)
        case .reel: return set(&info.reel, value)
        case .clipName: return set(&info.clipName, value)
        case .scene: return set(&info.scene, value)
        case .take: return set(&info.take, value)
        case .iso: return set(&info.iso, intValue(value, 6...409_600))
        case .ei: return set(&info.ei, intValue(value, 6...409_600))
        case .angle:
            guard !value.contains("/"), let a = number(value), a > 0, a <= 360 else { return false }
            if info.shutterAngle == nil && info.shutterSpeed == nil { info.shutterAngle = a }
            return true
        case .speed:
            guard let s = shutterSpeed(value) else { return false }
            if info.shutterAngle == nil && info.shutterSpeed == nil { info.shutterSpeed = s }
            return true
        case .shutterAny:
            let lower = value.lowercased()
            if lower.contains("°") || lower.contains("deg") { return apply(.angle, value, to: &info) }
            return apply(.speed, value, to: &info)
        case .kelvin: return set(&info.whiteBalance, intValue(value, 1500...20_000))
        case .tint:
            guard let t = number(value), abs(t) <= 200 else { return false }
            return set(&info.tint, t)
        case .nd:
            let k = value.lowercased()
            if k == "0" || k == "off" || k == "none" { return false }
            return set(&info.nd, value)
        case .lens: return notNumeric ? set(&info.lens, value) : false
        case .focal:
            guard let n = number(value), n >= 1, n <= 2000 else { return false }
            return set(&info.focalLength, n)
        case .focal35:
            guard let n = number(value), n >= 1, n <= 2000 else { return false }
            return set(&info.focalLength35, n)
        case .tStop: return set(&info.iris, irisText(value, defaultPrefix: "T"))
        case .fStop: return set(&info.iris, irisText(value, defaultPrefix: "f"))
        case .irisAny: return set(&info.iris, irisText(value, defaultPrefix: nil))
        case .focus: return set(&info.focusDistance, value)
        case .sensorMode: return set(&info.sensorMode, value)
        case .sensorFps:
            guard let n = number(value), n >= 1, n <= 2000 else { return false }
            return set(&info.sensorFps, n)
        case .projectFps:
            guard let n = number(value), n >= 1, n <= 2000 else { return false }
            return set(&info.projectFps, n)
        case .recordFormat: return set(&info.recordFormat, value)
        case .look:
            let k = value.lowercased()
            if !notNumeric || ["yes", "no", "true", "false", "on", "off", "none"].contains(k) { return false }
            return set(&info.look, value)
        case .date: return set(&info.captureDate, date(value))
        case .gps:
            guard let g = iso6709(value), info.latitude == nil else { return false }
            info.latitude = g.lat; info.longitude = g.lon; info.altitude = g.alt
            return true
        case .latitude:
            guard let n = plainDouble(value), abs(n) <= 90 else { return false }
            return set(&info.latitude, n)
        case .longitude:
            guard let n = plainDouble(value), abs(n) <= 180 else { return false }
            return set(&info.longitude, n)
        case .altitude: return set(&info.altitude, plainDouble(value))
        case .operatorName: return set(&info.operatorName, value)
        case .project: return set(&info.project, value)
        case .notes: return set(&info.notes, value)
        }
    }

    // MARK: - Sidecar XML (Sony M01, Canon, P2)

    private final class XMLCollector: NSObject, XMLParserDelegate {
        var root: String?
        var attrs: [String: String] = [:]                    // "Element.attribute", first occurrence
        var pairs: [(key: String, value: String)] = []      // <Item name value>, and leaf elements as "Parent.Element"
        private var stack: [String] = []
        private var hadChild: [Bool] = []
        private var text = ""

        private func local(_ s: String) -> String { s.split(separator: ":").last.map(String.init) ?? s }

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            let name = local(elementName)
            if root == nil { root = name }
            if !hadChild.isEmpty { hadChild[hadChild.count - 1] = true }
            for (k, v) in attributeDict {
                let key = name + "." + local(k)
                if attrs[key] == nil { attrs[key] = v }
            }
            if name == "Item" || name == "Meta", let n = attributeDict["name"], let v = attributeDict["value"] ?? attributeDict["content"],
               pairs.count < 2000 {
                pairs.append((key: n, value: v))
            }
            stack.append(name)
            hadChild.append(false)
            text = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if text.count < 400 { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            let name = stack.popLast() ?? local(elementName)
            let leaf = !(hadChild.popLast() ?? true)
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if leaf && !t.isEmpty && t.count <= 200 && pairs.count < 2000 {
                pairs.append((key: (stack.last.map { $0 + "." } ?? "") + name, value: t))
            }
            text = ""
        }
    }

    /// Camera fields from a sidecar XML. NonRealTimeMeta (Sony, and Canon XF-AVC, which writes the same shape)
    /// gets its attributes mapped; Group items and leaf elements of any XML go through the key table.
    static func fromXML(_ data: Data) -> CameraInfo {
        let parser = XMLParser(data: data)
        let c = XMLCollector()
        parser.delegate = c
        parser.shouldResolveExternalEntities = false
        parser.parse()
        var info = CameraInfo()
        if c.root == "NonRealTimeMeta" {
            func a(_ k: String) -> String? { c.attrs[k].flatMap(clean) }
            info.make = a("Device.manufacturer")
            info.model = a("Device.modelName")
            info.serial = a("Device.serialNo")
            info.lens = a("Lens.modelName")
            info.captureDate = a("CreationDate.value").flatMap(date)
            if let v = a("VideoFrame.captureFps") { apply(.sensorFps, v, to: &info) }
            if let v = a("VideoFrame.formatFps") { apply(.projectFps, v, to: &info) }
            info.recordFormat = a("VideoFrame.videoCodec")
        }
        info.merge(fromPairs(c.pairs))
        return info
    }

    // MARK: - DJI SRT

    /// The first entry of a DJI telemetry subtitle file:
    ///   2026-05-12 14:22:31.123
    ///   [iso: 100] [shutter: 1/640.0] [fnum: 2.8] [ev: 0] [ct: 5500] [focal_len: 24.00] [latitude: 42.81] [longitude: -85.51] [rel_alt: 50.3 abs_alt: 250.1]
    /// Older drones write "[fnum : 280]" (f-number × 100) and "longtitude". The older unbracketed Phantom
    /// format isn't read.
    static func dji(srt: String) -> CameraInfo {
        // Only the first entry: stop at the first blank line after some content.
        var block = ""
        for line in srt.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.isEmpty && block.contains("[") { break }
            block += line + "\n"
            if block.count > 4000 { break }
        }
        var info = CameraInfo()
        var values: [String: String] = [:]
        if let re = try? NSRegularExpression(pattern: #"\[\s*([A-Za-z_]+)\s*:\s*([^\]]+)\]"#) {
            for m in re.matches(in: block, range: NSRange(block.startIndex..., in: block)) {
                guard let k = Range(m.range(at: 1), in: block), let v = Range(m.range(at: 2), in: block) else { continue }
                let key = block[k].lowercased()
                if values[key] == nil { values[key] = block[v].trimmingCharacters(in: .whitespaces) }
            }
        }
        guard !values.isEmpty else { return info }
        if let v = values["iso"] { apply(.iso, v, to: &info) }
        if let v = values["shutter"] { info.shutterSpeed = shutterSpeed(v) }
        if let v = values["fnum"], var n = number(v) {
            if n >= 100 { n /= 100 }
            if n >= 0.5 && n <= 64 { info.iris = "f/" + trim(n, 2) }
        }
        if let v = values["ct"] { apply(.kelvin, v, to: &info) }
        if let v = values["focal_len"], let n = number(v), n >= 1, n < 200 { info.focalLength = n }
        let lat = values["latitude"].flatMap(plainDouble)
        let lon = (values["longitude"] ?? values["longtitude"]).flatMap(plainDouble)
        if let lat, let lon, !(lat == 0 && lon == 0), abs(lat) <= 90, abs(lon) <= 180 {
            info.latitude = lat
            info.longitude = lon
            if let alt = OffloadReport.firstMatch(#"abs_alt\s*:\s*(-?[0-9]+(?:\.[0-9]+)?)"#, in: block) { info.altitude = Double(alt) }
        }
        if let d = OffloadReport.firstMatch(#"(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})"#, in: block) { info.captureDate = date(d) }
        if !info.isEmpty { info.make = "DJI" }
        return info
    }

    // MARK: - Blackmagic sidecar

    /// A BRAW ".sidecar" (JSON). Nested objects are flattened to "outer.inner" and every key goes through the key
    /// table, so "iso", "white_balance_kelvin", "shutter_value", "lens_type", "reel_name"… fill their fields.
    static func blackmagicSidecar(_ data: Data) -> CameraInfo {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return CameraInfo() }
        var pairs: [(key: String, value: String)] = []
        func walk(_ o: Any, _ prefix: String) {
            if pairs.count > 500 { return }
            if let d = o as? [String: Any] {
                for (k, v) in d.sorted(by: { $0.key < $1.key }) { walk(v, prefix.isEmpty ? k : prefix + "." + k) }
            } else if let s = o as? String {
                pairs.append((key: prefix, value: s))
            } else if let n = o as? NSNumber {
                pairs.append((key: prefix, value: n.stringValue))
            }
        }
        walk(obj, "")
        return fromPairs(pairs)
    }

    // MARK: - Names the camera gave the clip

    static func fromFileName(_ path: String) -> CameraInfo {
        var info = CameraInfo()
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let parent = ((path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        let ext = (path as NSString).pathExtension.lowercased()
        // RED: <A001_C001_0101AB>.RDC/<A001_C001_0101AB>_001.R3D
        if ext == "r3d" && parent.uppercased().hasSuffix(".RDC") {
            let clip = (parent as NSString).deletingPathExtension
            info.make = "RED"
            if let g = groups(#"^([A-Z])([0-9]{3})_C[0-9]{3}_"#, clip) {
                info.cameraIndex = g[0]
                info.reel = g[0] + g[1]
                info.clipName = clip
            }
            return info
        }
        // ARRI / Canon / Sony Venice "A001C001_210615_…", Blackmagic "A001_06151230_C001".
        if let g = groups(#"^([A-Z])([0-9]{3})C[0-9]{3}_[0-9]{6}"#, stem) ?? groups(#"^([A-Z])([0-9]{3})_[0-9]{8}_C[0-9]{3}"#, stem) {
            info.cameraIndex = g[0]
            info.reel = g[0] + g[1]
        }
        return info
    }

    // MARK: - Stills

    static func still(_ path: String) -> CameraInfo {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, [kCGImageSourceShouldCache: false] as CFDictionary) as? [CFString: Any]
        else { return CameraInfo() }
        return fromImageProperties(props)
    }

    /// TIFF / EXIF / EXIF aux / GPS / DNG properties from ImageIO.
    static func fromImageProperties(_ props: [CFString: Any]) -> CameraInfo {
        var info = CameraInfo()
        func str(_ d: [CFString: Any]?, _ k: CFString) -> String? { (d?[k] as? String).flatMap(clean) }
        func num(_ d: [CFString: Any]?, _ k: CFString) -> Double? { (d?[k] as? NSNumber)?.doubleValue }
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let aux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any]
        let dng = props[kCGImagePropertyDNGDictionary] as? [CFString: Any]

        info.make = str(tiff, kCGImagePropertyTIFFMake)
        info.model = str(tiff, kCGImagePropertyTIFFModel) ?? str(dng, kCGImagePropertyDNGUniqueCameraModel)
        info.serial = str(exif, kCGImagePropertyExifBodySerialNumber) ?? str(aux, kCGImagePropertyExifAuxSerialNumber)
            ?? str(dng, kCGImagePropertyDNGCameraSerialNumber)
        info.firmware = str(aux, kCGImagePropertyExifAuxFirmware) ?? str(tiff, kCGImagePropertyTIFFSoftware)
        info.lens = str(exif, kCGImagePropertyExifLensModel) ?? str(aux, kCGImagePropertyExifAuxLensModel)
        info.operatorName = str(exif, kCGImagePropertyExifCameraOwnerName)
        if let list = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let first = list.first, first.intValue > 0 {
            info.iso = first.intValue
        }
        if let t = num(exif, kCGImagePropertyExifExposureTime), t > 0 {
            info.shutterSpeed = t < 1 ? "1/\(Int((1 / t).rounded()))" : trim(t, 1) + " s"
        }
        if let f = num(exif, kCGImagePropertyExifFNumber), f > 0 { info.iris = "f/" + trim(f, 2) }
        if let f = num(exif, kCGImagePropertyExifFocalLength), f > 0 { info.focalLength = f }
        if let f = num(exif, kCGImagePropertyExifFocalLenIn35mmFilm), f > 0 { info.focalLength35 = f }
        info.captureDate = str(exif, kCGImagePropertyExifDateTimeOriginal).flatMap(date)
        if var lat = num(gps, kCGImagePropertyGPSLatitude), var lon = num(gps, kCGImagePropertyGPSLongitude) {
            if (gps?[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased() == "S" { lat = -lat }
            if (gps?[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased() == "W" { lon = -lon }
            if !(lat == 0 && lon == 0) {
                info.latitude = lat
                info.longitude = lon
                if var alt = num(gps, kCGImagePropertyGPSAltitude) {
                    if (gps?[kCGImagePropertyGPSAltitudeRef] as? NSNumber)?.intValue == 1 { alt = -alt }
                    info.altitude = alt
                }
            }
        }
        return info
    }

    // MARK: - Report text

    /// One line per camera body, most clips first: "Sony ILME-FX6V · S/N 0012345 · FE 24-70mm F2.8 GM II ·
    /// EI 800–3200 · 180° · 3200–5600K". A last line counts the bodies left out.
    static func bodyLines(_ infos: [CameraInfo], limit: Int = 3) -> [String] {
        var order: [String] = []
        var groups: [String: [CameraInfo]] = [:]
        for i in infos {
            guard let body = i.bodyName else { continue }
            let key = body + "|" + (i.serial ?? "")
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(i)
        }
        let ranked = order.enumerated().sorted { a, b in
            let ca = groups[a.element]?.count ?? 0, cb = groups[b.element]?.count ?? 0
            return ca != cb ? ca > cb : a.offset < b.offset
        }.map(\.element)
        var lines: [String] = []
        for key in ranked.prefix(limit) {
            let g = groups[key] ?? []
            guard let first = g.first, let body = first.bodyName else { continue }
            var parts = [body]
            if let s = first.serial { parts.append("S/N " + s) }
            let lenses = unique(g.compactMap(\.lens))
            if !lenses.isEmpty {
                parts.append(lenses.prefix(2).joined(separator: ", ") + (lenses.count > 2 ? " and \(lenses.count - 2) more" : ""))
            } else if let f = rangeText(g.compactMap(\.focalLength), decimals: 1) {
                parts.append(f + "mm")
            }
            if let e = rangeText(g.compactMap { $0.ei.map { Double($0) } }, decimals: 0) { parts.append("EI " + e) }
            else if let i = rangeText(g.compactMap { $0.iso.map { Double($0) } }, decimals: 0) { parts.append("ISO " + i) }
            if let a = rangeText(g.compactMap(\.shutterAngle), decimals: 1) {
                parts.append(a + "°")
            } else {
                let speeds = unique(g.compactMap(\.shutterSpeed))
                if !speeds.isEmpty { parts.append(speeds.prefix(2).joined(separator: ", ") + (speeds.count > 2 ? "…" : "")) }
            }
            if let k = rangeText(g.compactMap { $0.whiteBalance.map { Double($0) } }, decimals: 0) { parts.append(k + "K") }
            if g.contains(where: { $0.offSpeed == true }) { parts.append("off-speed") }
            if order.count > 1 { parts.append(g.count == 1 ? "1 clip" : "\(g.count) clips") }
            lines.append(parts.joined(separator: " · "))
        }
        if order.count > limit {
            let more = order.count - limit
            lines.append("and \(more) more camera \(more == 1 ? "body" : "bodies")")
        }
        return lines
    }

    private static func unique(_ list: [String]) -> [String] {
        var seen = Set<String>()
        return list.filter { seen.insert($0).inserted }
    }

    /// "800" or "800–3200".
    static func rangeText(_ values: [Double], decimals: Int) -> String? {
        guard let lo = values.min(), let hi = values.max() else { return nil }
        return lo == hi ? trim(lo, decimals) : trim(lo, decimals) + "–" + trim(hi, decimals)
    }

    // MARK: - Values

    /// Trimmed text; nil for empty, NUL-padded or placeholder values.
    static func clean(_ s: String) -> String? {
        let t = s.replacingOccurrences(of: "\u{0}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t.count > 200 { return nil }
        if ["unknown", "n/a", "na", "-", "--", "null", "(null)"].contains(t.lowercased()) { return nil }
        return t
    }

    /// The first decimal number in the text: "F2.8" → 2.8, "23.98p" → 23.98, "5,600K" → 5600, "-0.5" → -0.5.
    static func number(_ s: String) -> Double? {
        var out = ""
        var seenDot = false
        let chars = Array(s.replacingOccurrences(of: ",", with: ""))
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let isDigit = ch.isASCII && ch.isNumber
            let started = out.contains(where: { $0.isNumber })
            if isDigit {
                out.append(ch)
            } else if ch == "." && started && !seenDot {
                out.append(ch)
                seenDot = true
            } else if (ch == "-" || ch == "+") && out.isEmpty, i + 1 < chars.count, chars[i + 1].isASCII && chars[i + 1].isNumber {
                if ch == "-" { out.append(ch) }
            } else if started {
                break
            }
            i += 1
        }
        while out.hasSuffix(".") { out.removeLast() }
        guard out.contains(where: { $0.isNumber }) else { return nil }
        return Double(out)
    }

    /// A number with nothing else around it (coordinates), "+42.5" allowed.
    static func plainDouble(_ s: String) -> Double? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("+") { t.removeFirst() }
        return Double(t)
    }

    static func intValue(_ s: String, _ range: ClosedRange<Int>) -> Int? {
        guard let n = number(s), n.isFinite else { return nil }
        let i = Int(n.rounded())
        return range.contains(i) ? i : nil
    }

    /// "1/50", "1/640.0" → "1/640"; seconds below 1 ("0.02") → "1/50". Bare numbers of 1 or more are ambiguous
    /// (a denominator or seconds) and are left out.
    static func shutterSpeed(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.contains("/") {
            let parts = t.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2, let a = number(parts[0]), let b = number(parts[1]), a > 0, b > 0 else { return nil }
            return trim(a, 1) + "/" + trim(b, 1)
        }
        guard let x = number(t), x > 0, x < 1 else { return nil }
        return "1/\(Int((1 / x).rounded()))"
    }

    /// "T2.0" → "T2", "F2.8" → "f/2.8"; a bare number takes the prefix the key implies, or none.
    static func irisText(_ value: String, defaultPrefix: String?) -> String? {
        guard let n = number(value), n >= 0.5, n <= 64 else { return nil }
        let t = value.trimmingCharacters(in: .whitespaces).lowercased()
        let num = trim(n, 2)
        if t.hasPrefix("t") { return "T" + num }
        if t.hasPrefix("f") { return "f/" + num }
        switch defaultPrefix {
        case "T": return "T" + num
        case "f": return "f/" + num
        default: return num
        }
    }

    /// Up to `decimals` places, trailing zeros removed: 180.0 → "180", 172.80 → "172.8".
    static func trim(_ x: Double, _ decimals: Int) -> String {
        var s = String(format: "%.\(max(0, decimals))f", x)
        if s.contains(".") {
            while s.hasSuffix("0") { s.removeLast() }
            if s.hasSuffix(".") { s.removeLast() }
        }
        return s
    }

    /// ISO 6709 in decimal degrees ("+42.8086-085.5163+250.000/"), as AVFoundation and iPhones write it.
    static func iso6709(_ s: String) -> (lat: Double, lon: Double, alt: Double?)? {
        guard let g = groups(#"^\s*([+-][0-9]{2}(?:\.[0-9]+)?)([+-][0-9]{3}(?:\.[0-9]+)?)([+-][0-9]+(?:\.[0-9]+)?)?"#, s),
              let lat = plainDouble(g[0]), let lon = plainDouble(g[1]) else { return nil }
        return (lat, lon, g.count > 2 ? plainDouble(g[2]) : nil)
    }

    private static let dateFormats = ["yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ", "yyyy-MM-dd'T'HH:mm:ssZZZZZ", "yyyy-MM-dd'T'HH:mm:ssZ",
                                      "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss",
                                      "yyyy:MM:dd HH:mm:ss", "yyyy/MM/dd HH:mm:ss", "yyyy-MM-dd"]
    private static let dateFormatters: [DateFormatter] = dateFormats.map { f in
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = f
        return d
    }

    static func date(_ s: String) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 10 else { return nil }
        for f in dateFormatters { if let d = f.date(from: t) { return d } }
        return nil
    }

    /// Capture groups of the first match ("" for a group that didn't take part); nil when nothing matches.
    static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1 else { return nil }
        var out: [String] = []
        for k in 1..<m.numberOfRanges {
            if let r = Range(m.range(at: k), in: text) { out.append(String(text[r])) }
            else if k < m.numberOfRanges - 1 { out.append("") }     // keep positions; a missing last group is dropped
        }
        return out
    }
}

// MARK: - Into the reports

extension OffloadReport {
    /// Reads the clip's camera metadata (see CameraMeta) and names the camera from it when nothing else did.
    static func attachCameraInfo(_ c: inout Clip, path: String) {
        guard c.kind != .audio else { return }
        let info = CameraMeta.read(path: path, avAsset: nil)
        guard !info.isEmpty else { return }
        c.cameraInfo = info
        if c.camera == nil { c.camera = info.bodyName }
    }
}
