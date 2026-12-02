import Foundation
import CoreImage
import ImageIO

// Self-test for JPEGs from raw photos. Writes a small linear DNG by hand (64x48, 16-bit RGB, rotated 90° by its
// orientation tag, with a make and model) and develops it the way a camera raw is developed. If this Mac's raw
// engine won't open the hand-made DNG, that part is reported as INFO and the rest still runs: the JPEG writer
// on a stand-in picture (sizes, metadata, colour profile, thumbnail), naming that never overwrites, the
// listing (JPEG folders, non-raw files and CinemaDNG clips skipped), files macOS can't decode, stopping, and
// settings that older presets don't have.

enum PhotoTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let root = base + "/photos"
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)

        // 1. Sizes: the long edge is limited, the shape kept, and nothing is enlarged.
        func sized(_ w: Int, _ h: Int, _ s: PhotoSettings.Size, _ ew: Int, _ eh: Int) -> Bool {
            let o = PhotoMaker.outputSize(width: w, height: h, size: s)
            return o.width == ew && o.height == eh
        }
        check(sized(6000, 4000, .hd, 2048, 1365) && sized(4000, 6000, .uhd, 2560, 3840)
              && sized(6000, 4000, .full, 6000, 4000) && sized(1600, 1200, .uhd, 1600, 1200)
              && sized(8192, 5464, .uhd, 3840, 2561),
              "photos: JPEG sizes limit the long edge to 2048/3840, keep the shape and never enlarge")

        // 2. Settings travel in copy settings and presets; files saved before this option still load.
        var o = TransferOptions()
        o.verify = .both
        o.photos.enabled = true
        o.photos.size = .uhd
        o.photos.quality = 0.95
        o.photos.color = .displayP3
        o.photos.outputFolder = "/Volumes/Photos SSD/JPEGs"
        let encoded = try? JSONEncoder().encode(o)
        let back = encoded.flatMap { try? JSONDecoder().decode(TransferOptions.self, from: $0) }
        check(back?.photos == o.photos && back?.verify == .both, "photos: JPEG settings survive a JSON round trip")
        var stripped: Data?
        if let encoded, var dict = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] {
            dict.removeValue(forKey: "photos")
            stripped = try? JSONSerialization.data(withJSONObject: dict)
        }
        let old = stripped.flatMap { try? JSONDecoder().decode(TransferOptions.self, from: $0) }
        check(old != nil && old?.photos == PhotoSettings() && old?.verify == .both,
              "photos: copy settings saved before the JPEG option still load, with it off")
        if let stripped, let opts = String(data: stripped, encoding: .utf8) {
            let presets = PresetStore.decode(Data(#"[{"name":"Old","options":"#.utf8) + Data(opts.utf8) + Data("}]".utf8))
            check(presets.count == 1 && presets[0].options.verify == .both && !presets[0].options.photos.enabled,
                  "photos: an older preset keeps its copy settings")
        } else {
            check(false, "photos: an older preset keeps its copy settings")
        }
        let odd = try? JSONDecoder().decode(PhotoSettings.self, from: Data(#"{"quality":0.87,"size":"huge","outputFolder":""}"#.utf8))
        check(odd?.quality == 0.9 && odd?.size == .full && odd?.outputFolder == nil,
              "photos: odd saved settings fall back to sensible ones")

        // 3. Listing: raw files only, JPEG and Proxy folders skipped, CinemaDNG clips noted once.
        let list = root + "/list"
        func touch(_ rel: String, _ bytes: Int = 16) {
            let p = list + "/" + rel
            try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: p, contents: Data(repeating: 7, count: bytes))
        }
        for n in ["DSC0001.ARW", "IMG_0002.CR3", "Upper.NEF", "x.RAF", "a.TIFF", "b.JPG", "c.HEIC", "clip.mov",
                  "._IMG_0002.CR3", "IMG_0003.CR3.stowmap-partial", "JPEG/IMG_9.dng", "Proxy/P.dng"] {
            touch("card/" + n)
        }
        for i in 1...30 { touch(String(format: "cdng/A001_C001_0101AB_%06d.dng", i)) }
        for i in 1...30 { touch(String(format: "drone/DJI_%04d.DNG", i)) }
        for i in 1...30 { touch(String(format: "leica/L10%05d.DNG", 4300 + i)) }
        let found = PhotoMaker.photos(under: [list], keepGoing: { true })
        let names = Set(found.photos.map { ($0 as NSString).lastPathComponent })
        check(names.isSuperset(of: ["DSC0001.ARW", "IMG_0002.CR3", "Upper.NEF", "x.RAF"])
              && !names.contains("a.TIFF") && !names.contains("b.JPG") && !names.contains("c.HEIC") && !names.contains("clip.mov")
              && !names.contains("._IMG_0002.CR3") && !names.contains("IMG_9.dng") && !names.contains("P.dng")
              && !names.contains { $0.hasSuffix(PhotoMaker.partialSuffix) },
              "photos: the listing takes raw files only and skips JPEG/Proxy folders, hidden and partial files")
        check(found.sequences.count == 1 && (found.sequences.first.map { ($0 as NSString).lastPathComponent } == "cdng")
              && found.photos.count == 4 + 30 + 30,
              "photos: a CinemaDNG clip is skipped; drone and Leica DNG photos are not (\(found.photos.count) photos, \(found.sequences.count) clips)")

        // 4. Naming never overwrites: an untagged JPEG beside the photo counts as its own; a different photo's
        //    JPEG with the same name gets " 2".
        let names2 = root + "/names"
        try? fm.createDirectory(atPath: names2 + "/JPEG", withIntermediateDirectories: true)
        let rawA = names2 + "/X.CR3"
        fm.createFile(atPath: rawA, contents: Data(repeating: 1, count: 100))
        fm.createFile(atPath: names2 + "/JPEG/X.jpg", contents: Data(repeating: 2, count: 10))
        let sigA = PhotoMaker.signature(of: rawA)
        let jpegFolder = names2 + "/JPEG"
        check(PhotoMaker.chooseName(for: rawA, in: jpegFolder, beside: true, signature: sigA, taken: [])
              == .alreadyHad(jpegFolder + "/X.jpg"), "photos: an untagged JPEG of the same name beside the photo is left alone")
        check(PhotoMaker.chooseName(for: rawA, in: jpegFolder, beside: false, signature: sigA, taken: [])
              == .write(jpegFolder + "/X 2.jpg"), "photos: in a chosen folder, another JPEG of the same name gets \" 2\"")
        if PhotoMaker.writeTag("Other.CR3|5|1", to: jpegFolder + "/X.jpg") {
            check(PhotoMaker.chooseName(for: rawA, in: jpegFolder, beside: true, signature: sigA, taken: [])
                  == .write(jpegFolder + "/X 2.jpg"), "photos: a different photo's JPEG beside it gets \" 2\"")
            check(PhotoMaker.chooseName(for: rawA, in: jpegFolder, beside: true, signature: sigA, taken: [jpegFolder + "/X 2.jpg"])
                  == .write(jpegFolder + "/X 3.jpg"), "photos: a name another render is using is not reused")
            if let sigA { PhotoMaker.writeTag(sigA, to: jpegFolder + "/X.jpg") }
            check(PhotoMaker.chooseName(for: rawA, in: jpegFolder, beside: false, signature: sigA, taken: [])
                  == .alreadyHad(jpegFolder + "/X.jpg"), "photos: a JPEG tagged with this photo counts as already made")
        } else {
            print("INFO  photos: this disk doesn't keep extended attributes; tag checks skipped")
        }

        // 5. The JPEG writer on a stand-in picture: exact size, metadata copied, upright, profile, thumbnail.
        let standIn = CIImage(color: CIColor(red: 0.8, green: 0.45, blue: 0.2)).cropped(to: CGRect(x: 0, y: 0, width: 3000, height: 2000))
        let props: [String: Any] = [
            kCGImagePropertyOrientation as String: 6,
            kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFMake as String: "Stowmap Test",
                                                       kCGImagePropertyTIFFModel as String: "Synthetic",
                                                       kCGImagePropertyTIFFOrientation as String: 6],
            kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifDateTimeOriginal as String: "2026:03:07 10:00:00"],
            kCGImagePropertyGPSDictionary as String: [kCGImagePropertyGPSLatitude as String: 42.79,
                                                      kCGImagePropertyGPSLatitudeRef as String: "N",
                                                      kCGImagePropertyGPSLongitude as String: 85.51,
                                                      kCGImagePropertyGPSLongitudeRef as String: "W"],
        ]
        for color in PhotoSettings.ColorSpace.allCases {
            var s = PhotoSettings()
            s.size = .hd
            s.color = color
            let out = root + "/standin-\(color.rawValue).jpg"
            let t = PhotoMaker.outputSize(width: 3000, height: 2000, size: .hd)
            let err = PhotoMaker.writeJPEG(standIn, width: t.width, height: t.height, properties: props, settings: s, to: out)
            check(err == nil, "photos: writes a \(color.title) JPEG (\(err ?? "ok"))")
            guard err == nil, let info = readJPEG(out) else { continue }
            check(info.width == 2048 && info.height == 1365, "photos: the 2K JPEG is 2048x1365 (\(info.width)x\(info.height))")
            check(info.orientation == 1, "photos: the JPEG is tagged upright (orientation \(info.orientation))")
            check(info.make == "Stowmap Test" && info.model == "Synthetic", "photos: make and model are copied")
            check(info.dateOriginal == "2026:03:07 10:00:00", "photos: the capture date is copied")
            check(abs((info.latitude ?? 0) - 42.79) < 0.001, "photos: GPS is copied")
            let wanted = color == .sRGB ? "sRGB" : "P3"
            check(info.profile.contains(wanted), "photos: the JPEG carries a \(color.title) profile (\(info.profile))")
            check(info.thumbnail, "photos: a thumbnail is embedded")
        }

        // 6. Files macOS can't decode are noted, and leave nothing behind; the raw files are never changed.
        let bad = root + "/bad"
        try? fm.createDirectory(atPath: bad, withIntermediateDirectories: true)
        let fake = bad + "/IMG_0001.CR3"
        fm.createFile(atPath: fake, contents: Data(repeating: 0, count: 4096))
        fm.createFile(atPath: bad + "/IMG_0001.JPG", contents: Data(repeating: 9, count: 64))
        let badRun = PhotoMaker(settings: PhotoSettings()).run(PhotoMaker.photos(under: [bad], keepGoing: { true }))
        check(badRun.count == 1 && badRun.first?.outcome == .unsupported && badRun.first?.note == PhotoMaker.unsupportedNote,
              "photos: a raw file macOS can't decode is noted (\(badRun.first?.note ?? "no result"))")
        check(!fm.fileExists(atPath: bad + "/JPEG"), "photos: no JPEG folder is left when nothing was made")
        check(fm.contents(atPath: fake) == Data(repeating: 0, count: 4096), "photos: the raw file is unchanged")
        check(PhotoJobs.summary(badRun, stopped: false) == "0 JPEGs made, 1 couldn't be made"
              && PhotoJobs.state(badRun, stopped: false) == .attention, "photos: the job summary counts what couldn't be made")

        // 7. Stopped before starting: nothing made.
        let stopDir = root + "/stop"
        try? fm.createDirectory(atPath: stopDir, withIntermediateDirectories: true)
        fm.createFile(atPath: stopDir + "/A.CR3", contents: Data(repeating: 0, count: 64))
        let stopper = PhotoMaker(settings: PhotoSettings())
        stopper.cancel()
        let stopped = stopper.run(PhotoMaker.photos(under: [stopDir], keepGoing: { true }))
        check(stopped.isEmpty && !fm.fileExists(atPath: stopDir + "/JPEG"), "photos: a stopped job leaves nothing behind")

        // 8. A real raw: the hand-made DNG through the whole job.
        let dngDir = root + "/dng"
        try? fm.createDirectory(atPath: dngDir, withIntermediateDirectories: true)
        let dng = dngDir + "/IMG_0001.dng"
        guard makeDNG(at: dng, width: 64, height: 48, orientation: 6) else {
            check(false, "photos: wrote a test DNG")
            return
        }
        let dngBytes = fm.contents(atPath: dng)
        // Opening isn't enough: some Macs open a hand-made DNG but can't decode it (native size 0, empty picture).
        guard let filter = CIRAWFilter(imageURL: URL(fileURLWithPath: dng)), let probe = filter.outputImage,
              filter.nativeSize.width > 0, !probe.extent.isEmpty, !probe.extent.isInfinite else {
            print("INFO  photos: this Mac's raw engine won't open the hand-made DNG; the raw path was not exercised")
            let r = PhotoMaker(settings: PhotoSettings()).run(PhotoMaker.photos(under: [dngDir], keepGoing: { true }))
            check(r.first?.outcome == .unsupported && !fm.fileExists(atPath: dngDir + "/JPEG"),
                  "photos: an undecodable DNG is noted and leaves nothing behind")
            return
        }
        print("INFO  photos: test DNG opens, native size \(Int(filter.nativeSize.width))x\(Int(filter.nativeSize.height)), orientation \(filter.orientation.rawValue)")
        fm.createFile(atPath: dngDir + "/IMG_0001.JPG", contents: Data(repeating: 9, count: 64))     // the camera's own JPEG
        let first = PhotoMaker(settings: PhotoSettings()).run(PhotoMaker.photos(under: [dngDir], keepGoing: { true }))
        let made = dngDir + "/JPEG/IMG_0001.jpg"
        check(first.count == 1 && first.first?.outcome == .made && fm.fileExists(atPath: made),
              "photos: the DNG is developed to JPEG/IMG_0001.jpg (\(first.first?.note ?? "no result"))")
        if let info = readJPEG(made) {
            check(info.width == 48 && info.height == 64 && info.orientation == 1,
                  "photos: the picture is turned upright (\(info.width)x\(info.height), orientation \(info.orientation))")
            check(info.make == "Stowmap Test" && info.model == "Synthetic", "photos: the DNG's make and model are in the JPEG")
        } else {
            check(false, "photos: the JPEG made from the DNG reads back")
        }
        check(PhotoMaker.readTag(made) == PhotoMaker.signature(of: dng), "photos: the JPEG is tagged with the photo it came from")
        let leftovers = ((try? fm.contentsOfDirectory(atPath: dngDir + "/JPEG")) ?? []).filter { $0.hasSuffix(PhotoMaker.partialSuffix) }
        check(leftovers.isEmpty, "photos: no partial files are left")
        check(fm.contents(atPath: dng) == dngBytes && fm.contents(atPath: dngDir + "/IMG_0001.JPG") == Data(repeating: 9, count: 64),
              "photos: the raw file and the camera's JPEG are unchanged")
        let second = PhotoMaker(settings: PhotoSettings()).run(PhotoMaker.photos(under: [dngDir], keepGoing: { true }))
        check(second.first?.outcome == .alreadyHad, "photos: a second run reports \"already had a JPEG\"")

        // Two cards with the same photo name into one chosen folder: both kept.
        let cards = root + "/cards"
        for c in ["A", "B"] {
            try? fm.createDirectory(atPath: cards + "/" + c, withIntermediateDirectories: true)
            try? fm.copyItem(atPath: dng, toPath: cards + "/\(c)/IMG_0001.dng")
        }
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: cards + "/B/IMG_0001.dng")
        var chosen = PhotoSettings()
        chosen.outputFolder = root + "/chosen"
        chosen.size = .hd
        try? fm.createDirectory(atPath: root + "/chosen", withIntermediateDirectories: true)
        let both = PhotoMaker(settings: chosen).run(PhotoMaker.photos(under: [cards], keepGoing: { true }))
        let outNames = Set((try? fm.contentsOfDirectory(atPath: root + "/chosen")) ?? [])
        check(both.filter { $0.outcome == .made }.count == 2 && outNames == ["IMG_0001.jpg", "IMG_0001 2.jpg"],
              "photos: two photos with one name in a chosen folder are both kept (\(outNames.sorted()))")
        if let small = readJPEG(root + "/chosen/IMG_0001.jpg") {
            check(small.width == 48 && small.height == 64, "photos: a small photo isn't enlarged to 2K")
        }
    }

    // MARK: reading a JPEG back

    struct JPEGInfo {
        var width = 0, height = 0, orientation = 0
        var make = "", model = "", dateOriginal = ""
        var latitude: Double?
        var profile = ""
        var thumbnail = false
    }

    static func readJPEG(_ path: String) -> JPEGInfo? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any] else { return nil }
        var info = JPEGInfo()
        info.width = (p[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0
        info.height = (p[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0
        info.orientation = (p[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue ?? 1
        let tiff = p[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:]
        info.make = tiff[kCGImagePropertyTIFFMake as String] as? String ?? ""
        info.model = tiff[kCGImagePropertyTIFFModel as String] as? String ?? ""
        let exif = p[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        info.dateOriginal = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String ?? ""
        let gps = p[kCGImagePropertyGPSDictionary as String] as? [String: Any] ?? [:]
        info.latitude = (gps[kCGImagePropertyGPSLatitude as String] as? NSNumber)?.doubleValue
        info.profile = p[kCGImagePropertyProfileName as String] as? String ?? ""
        let opts: [String: Any] = [kCGImageSourceCreateThumbnailFromImageIfAbsent as String: false,
                                   kCGImageSourceCreateThumbnailFromImageAlways as String: false]
        info.thumbnail = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) != nil
        return info
    }

    // MARK: a hand-made DNG

    private enum Value {
        case byte([UInt8]), ascii(String), short([UInt16]), long([UInt32]), rational([(UInt32, UInt32)]), srational([(Int32, Int32)])
    }

    /// A minimal uncompressed linear DNG (16-bit RGB in IFD 0) whose colour space is linear sRGB.
    static func makeDNG(at path: String, width: Int, height: Int, orientation: UInt16) -> Bool {
        func le16(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8)] }
        func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8((v >> 8) & 0xff), UInt8((v >> 16) & 0xff), UInt8(v >> 24)] }
        func encode(_ v: Value) -> (type: UInt16, count: UInt32, bytes: [UInt8]) {
            switch v {
            case .byte(let b): return (1, UInt32(b.count), b)
            case .ascii(let s):
                let b = Array(s.utf8) + [0]
                return (2, UInt32(b.count), b)
            case .short(let a): return (3, UInt32(a.count), a.flatMap { le16($0) })
            case .long(let a): return (4, UInt32(a.count), a.flatMap { le32($0) })
            case .rational(let a): return (5, UInt32(a.count), a.flatMap { le32($0.0) + le32($0.1) })
            case .srational(let a):
                return (10, UInt32(a.count), a.flatMap { le32(UInt32(bitPattern: $0.0)) + le32(UInt32(bitPattern: $0.1)) })
            }
        }
        let w = UInt32(width), h = UInt32(height)
        let pixelBytes = UInt32(width * height * 6)
        // XYZ (D65) to linear sRGB, so the "camera" sees sRGB primaries.
        let m: [Double] = [3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415, 0.0557, -0.2040, 1.0570]
        func entries(stripOffset: UInt32) -> [(UInt16, Value)] {
            var e: [(UInt16, Value)] = []
            e.append((254, .long([0])))                 // main image
            e.append((256, .long([w])))
            e.append((257, .long([h])))
            e.append((258, .short([16, 16, 16])))
            e.append((259, .short([1])))                // uncompressed
            e.append((262, .short([34892])))            // linear raw
            e.append((271, .ascii("Stowmap Test")))
            e.append((272, .ascii("Synthetic")))
            e.append((273, .long([stripOffset])))
            e.append((274, .short([orientation])))
            e.append((277, .short([3])))
            e.append((278, .long([h])))
            e.append((279, .long([pixelBytes])))
            e.append((284, .short([1])))
            e.append((306, .ascii("2026:03:07 10:00:00")))
            e.append((50706, .byte([1, 4, 0, 0])))      // DNGVersion
            e.append((50707, .byte([1, 1, 0, 0])))      // DNGBackwardVersion
            e.append((50708, .ascii("Stowmap Synthetic")))
            e.append((50717, .long([65535, 65535, 65535])))     // WhiteLevel
            let matrix: [(Int32, Int32)] = m.map { (Int32(($0 * 10000).rounded()), Int32(10000)) }
            e.append((50721, .srational(matrix)))       // ColorMatrix1
            let neutral: [(UInt32, UInt32)] = [(1, 1), (1, 1), (1, 1)]
            e.append((50728, .rational(neutral)))       // AsShotNeutral
            e.append((50778, .short([21])))             // CalibrationIlluminant1: D65
            return e
        }
        func build(stripOffset: UInt32) -> (ifd: [UInt8], data: [UInt8]) {
            let list = entries(stripOffset: stripOffset)
            let dataStart = UInt32(8 + 2 + 12 * list.count + 4)
            var ifd = le16(UInt16(list.count))
            var data: [UInt8] = []
            for (tag, value) in list {
                let e = encode(value)
                ifd += le16(tag) + le16(e.type) + le32(e.count)
                if e.bytes.count <= 4 {
                    ifd += e.bytes + [UInt8](repeating: 0, count: 4 - e.bytes.count)
                } else {
                    ifd += le32(dataStart + UInt32(data.count))
                    data += e.bytes
                    if data.count % 2 == 1 { data.append(0) }
                }
            }
            ifd += le32(0)
            return (ifd, data)
        }
        let draft = build(stripOffset: 0)
        let stripOffset = UInt32(8 + draft.ifd.count + draft.data.count)
        let final = build(stripOffset: stripOffset)
        var file: [UInt8] = [0x49, 0x49, 42, 0] + le32(8) + final.ifd + final.data
        file.reserveCapacity(file.count + Int(pixelBytes))
        for y in 0..<height {
            for x in 0..<width {
                let r = UInt16(Double(x) / Double(max(1, width - 1)) * 50000 + 4000)
                let g = UInt16(Double(y) / Double(max(1, height - 1)) * 50000 + 4000)
                let b = UInt16(20000)
                file += le16(r) + le16(g) + le16(b)
            }
        }
        return FileManager.default.createFile(atPath: path, contents: Data(file))
    }
}
