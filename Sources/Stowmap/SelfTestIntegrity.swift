import Foundation
import ImageIO
import UniformTypeIdentifiers
import Compression
import SQLite3

// Self-test for the Integrity checks: builds real files of each kind, good and damaged, and makes sure
// each is judged correctly. Part of `Stowmap --selftest`.

enum IntegrityTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = base + "/integrity"
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        func judge(_ path: String, manifest: ManifestEntry? = nil) -> IntegrityFinding {
            IntegrityChecker.check(path: path, manifest: manifest, options: CheckOptions(), meter: IOMeter(),
                                   progress: CheckProgress(), keepGoing: { true })
        }
        func save(_ name: String, _ bytes: [UInt8]) -> String {
            let p = dir + "/" + name
            fm.createFile(atPath: p, contents: Data(bytes))
            return p
        }
        func show(_ f: IntegrityFinding) -> String { "\(f.verdict.title) · \(f.format) · \(f.method) · \(f.detail)" }
        func expect(_ f: IntegrityFinding, _ v: IntegrityVerdict, _ name: String, contains: String? = nil) {
            let ok = f.verdict == v && (contains.map { f.detail.contains($0) || f.method.contains($0) || f.format.contains($0) } ?? true)
            check(ok, name)
            if !ok { print("      got: \(show(f))") }
        }

        // MARK: QuickTime / MP4

        let avc = Movie.build(codec: "avc1", frames: 30, moovFirst: false)
        expect(judge(save("good.mp4", avc.bytes)), .good, "integrity: a clean H.264 movie passes, every frame parsed", contains: "Every frame")

        var zeroed = avc.bytes
        let f10 = avc.frames[10]
        for k in f10.offset..<(f10.offset + f10.size) { zeroed[k] = 0 }
        expect(judge(save("zeroed.mp4", zeroed)), .damaged, "integrity: a frame of zeros is found", contains: "zeros")

        var pattern = avc.bytes
        let f15 = avc.frames[15]
        pattern[f15.offset + 40] = 0; pattern[f15.offset + 41] = 0; pattern[f15.offset + 42] = 1
        expect(judge(save("pattern.mp4", pattern)), .damaged, "integrity: a forbidden byte pattern inside one H.264 frame is found")

        var chain = avc.bytes
        let f20 = avc.frames[20]
        chain[f20.offset] = 0x7F                      // NAL length now runs far past the frame
        expect(judge(save("chain.mp4", chain)), .damaged, "integrity: a broken NAL length chain is found")

        let cutIndex = Array(avc.bytes.prefix(avc.frames[25].offset))
        expect(judge(save("noindex.mp4", cutIndex)), .damaged, "integrity: a recording that never got its index is caught", contains: "index")

        let front = Movie.build(codec: "avc1", frames: 30, moovFirst: true)
        expect(judge(save("front.mp4", front.bytes)), .good, "integrity: an index-first movie passes")
        let truncated = Array(front.bytes.prefix(front.frames[27].offset + 5))
        expect(judge(save("truncated.mp4", truncated)), .damaged, "integrity: a cut-off movie reports the missing frames", contains: "plays until")

        let prores = Movie.build(codec: "apch", frames: 24, moovFirst: false)
        let proPath = save("good.mov", prores.bytes)
        expect(judge(proPath), .good, "integrity: a clean ProRes movie passes", contains: "ProRes 422 HQ")
        var badPro = prores.bytes
        let p5 = prores.frames[5]
        badPro[p5.offset + 4] = 0x78                  // 'icpf' becomes 'xcpf'
        expect(judge(save("bad.mov", badPro)), .damaged, "integrity: a damaged ProRes frame is found")

        // MARK: MXF

        let mxf = MXF.build(footer: true)
        expect(judge(save("good.mxf", mxf)), .good, "integrity: a clean MXF passes", contains: "footer")
        expect(judge(save("nofooter.mxf", MXF.build(footer: false))), .suspect, "integrity: an MXF without a footer is suspect")
        expect(judge(save("cut.mxf", Array(mxf.prefix(mxf.count - 40_000)))), .damaged, "integrity: a cut-off MXF is damaged")
        var brokenMXF = mxf
        brokenMXF[MXF.secondKey] = 0x99
        expect(judge(save("broken.mxf", brokenMXF)), .damaged, "integrity: a broken MXF packet is found")

        // MARK: pictures

        if let png = picture(type: UTType.png.identifier), let jpg = picture(type: UTType.jpeg.identifier) {
            expect(judge(save("good.png", png)), .good, "integrity: a clean PNG decodes and its checksums match")
            var badPNG = png
            if let idat = find(Array("IDAT".utf8), in: badPNG) { badPNG[idat + 20] ^= 0x5A }
            expect(judge(save("bad.png", badPNG)), .damaged, "integrity: a changed PNG fails its chunk checksum")
            expect(judge(save("good.jpg", jpg)), .good, "integrity: a clean JPEG decodes")
            let cutJPG = save("cut.jpg", Array(jpg.prefix(jpg.count * 6 / 10)))
            expect(judge(cutJPG), .damaged, "integrity: a cut-off JPEG is found")
            // Salvage needs a photo big enough that a cut leaves picture data, not just headers.
            if let big = picture(type: UTType.jpeg.identifier, size: 640) {
                let cutBig = save("cut-big.jpg", Array(big.prefix(big.count * 6 / 10)))
                do {
                    let s = try Salvage.picture(cutBig)
                    let saved = judge(s.path)
                    check(fm.fileExists(atPath: s.path) && s.kept > 0 && s.kept <= 1 && saved.verdict == .good,
                          "integrity: the readable part of a cut-off JPEG is salvaged to a new file (\(Int(s.kept * 100))% kept)")
                    if saved.verdict != .good { print("      salvaged file: \(show(saved))") }
                } catch {
                    check(false, "integrity: the readable part of a cut-off JPEG is salvaged to a new file")
                    print("      salvage said: \(error.localizedDescription)")
                }
            }
        } else {
            check(false, "integrity: test pictures could be made")
        }

        // MARK: audio

        let wav = wave(seconds: 2)
        expect(judge(save("good.wav", wav)), .good, "integrity: a clean WAV passes")
        expect(judge(save("cut.wav", Array(wav.prefix(wav.count / 2)))), .damaged, "integrity: a cut-off WAV reports missing audio", contains: "audio")

        // After Effects writes big-endian RIFX with odd-sized chunks and no padding byte.
        var aep: [UInt8] = []
        for (id, len) in [("head", 7), ("LIST", 301), ("Utf8", 13), ("LIST", 2000)] {
            aep += Array(id.utf8)
            aep += be32(len)
            aep += (0..<len).map { UInt8(truncatingIfNeeded: $0 &* 3 | 1) }
        }
        let aepFile = cat([Array("RIFX".utf8), be32(aep.count + 4), Array("Egg!".utf8), aep])
        expect(judge(save("project.aep", aepFile)), .good, "integrity: an After Effects project with unpadded chunks passes")
        expect(judge(save("cut.aep", Array(aepFile.prefix(aepFile.count - 500)))), .damaged, "integrity: a cut-off After Effects project is found")

        // MARK: archives

        let zipBytes = zipArchive([("notes.txt", Array(String(repeating: "Brace Homes edit notes. ", count: 400).utf8), false),
                            ("timeline.xml", Array(String(repeating: "<clip name=\"A003\"/>\n", count: 3000).utf8), true)])
        expect(judge(save("project.drp", zipBytes)), .good, "integrity: a clean ZIP-based project passes every entry checksum")
        var badZip = zipBytes
        badZip[zipBytes.count / 2] ^= 0xFF
        expect(judge(save("bad.drp", badZip)), .damaged, "integrity: a damaged ZIP entry is found")

        let gz = gzipFile(Array(String(repeating: "<Sequence ObjectID=\"12\"/>\n", count: 5000).utf8))
        expect(judge(save("edit.prproj", gz)), .good, "integrity: a clean Premiere project unpacks and its checksum matches")
        var badGz = gz
        badGz[gz.count - 6] ^= 0xFF
        expect(judge(save("bad.prproj", badGz)), .damaged, "integrity: a changed Premiere project fails its checksum")

        // Big entries: the packed data spans several reads and unpacks to more than the decoder's buffer.
        var seed: UInt32 = 12345
        let noise: [UInt8] = (0..<10_500_000).map { _ in seed = seed &* 1_664_525 &+ 1_013_904_223; return UInt8(truncatingIfNeeded: seed >> 24) }
        let bigZip = zipArchive([("project.xml", noise, true), ("notes.txt", Array(noise.prefix(300_000)), false)])
        expect(judge(save("big.drp", bigZip)), .good, "integrity: a ZIP with a large packed entry passes")
        expect(judge(save("big.prproj", gzipFile(noise))), .good, "integrity: a large Premiere project passes")
        var bigBad = bigZip
        bigBad[4_000_000] ^= 0x10
        expect(judge(save("bigbad.drp", bigBad)), .damaged, "integrity: damage deep inside a large ZIP entry is found")

        // MARK: plain files

        expect(judge(save("zeros.r3d", [UInt8](repeating: 0, count: 2_000_000))), .damaged, "integrity: a file of only zeros is damaged", contains: "zeros")
        expect(judge(save("data.bin", (0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 7) })),
               .readable, "integrity: an unknown file is read in full")

        // MARK: database

        let dbPath = dir + "/catalog.lrcat"
        var db: OpaquePointer?
        if sqlite3_open(dbPath, &db) == SQLITE_OK {
            sqlite3_exec(db, "CREATE TABLE photos(id INTEGER PRIMARY KEY, name TEXT); INSERT INTO photos(name) VALUES ('A'),('B');", nil, nil, nil)
            sqlite3_close(db)
            expect(judge(dbPath), .good, "integrity: a healthy database passes its integrity check")
        } else {
            check(false, "integrity: a test database could be made")
        }

        // MARK: checksum lists

        let listed = dir + "/listed"
        try? fm.createDirectory(atPath: listed, withIntermediateDirectories: true)
        let one = listed + "/one.bin", two = listed + "/two.bin", three = listed + "/three.bin"
        fm.createFile(atPath: one, contents: Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0 &* 13) }))
        fm.createFile(atPath: two, contents: Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 &* 17) }))
        fm.createFile(atPath: three, contents: Data((0..<90_000).map { UInt8(truncatingIfNeeded: $0 &* 19) }))
        let h1 = FileHasher.hashFile(one, kind: .xxh64) ?? "", h2 = FileHasher.hashFile(two, kind: .xxh64) ?? ""
        let h3 = FileHasher.hashFile(three, kind: .md5) ?? ""
        try? "\(h1)  one.bin\n\(h2)  two.bin\n".write(toFile: listed + "/Card.xxh64", atomically: true, encoding: .utf8)
        let mhl = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist version="1.1"><creatorinfo><tool>Silverstack 8</tool></creatorinfo>
        <hash><file>three.bin</file><size>90000</size><md5>\(h3)</md5></hash></hashlist>
        """
        try? mhl.write(toFile: listed + "/Card.mhl", atomically: true, encoding: .utf8)
        // two.bin changes after it was listed.
        if let h = FileHandle(forWritingAtPath: two) { h.seek(toFileOffset: 30_000); h.write(Data([1, 2, 3])); h.closeFile() }

        let scan = IntegrityScan(options: CheckOptions())
        scan.run(roots: [listed])
        let results = scan.results(from: 0)
        func result(_ name: String) -> IntegrityFinding? { results.first { $0.name == name }?.finding }
        check(results.count == 5, "integrity: a folder scan checks every file (\(results.count) of 5)")
        check(result("one.bin")?.verdict == .good && result("one.bin")?.method.contains("Card.xxh64") == true,
              "integrity: a file matching a plain checksum list is proven good")
        check(result("two.bin")?.verdict == .damaged, "integrity: a file changed since its checksum list is damaged")
        check(result("three.bin")?.verdict == .good && result("three.bin")?.method.contains("Silverstack") == true,
              "integrity: an MHL list's MD5 is used and credited")
        if let r = result("three.bin"), r.verdict != .good { print("      got: \(show(r))") }

        // MARK: other copies and restore

        let project = dir + "/project", backup = dir + "/cold"
        try? fm.createDirectory(atPath: project, withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: backup, withIntermediateDirectories: true)
        let damagedPath = project + "/A003.mov", cleanPath = backup + "/A003.mov"
        fm.createFile(atPath: damagedPath, contents: Data(badPro))
        fm.createFile(atPath: cleanPath, contents: Data(prores.bytes))
        let found = CopyHunt.backups([backup], names: ["A003.mov"], keepGoing: { true })
        check(found["A003.mov"]?.count == 1, "integrity: a copy in a backup folder is found by name")
        let cmp = CopyHunt.compare(damagedPath, cleanPath, keepGoing: { true })
        check(!cmp.same && cmp.text.contains("1 place"), "integrity: the copies are compared byte for byte (\(cmp.text))")
        if let kept = try? CopyHunt.restore(clean: cleanPath, over: damagedPath) {
            check(judge(damagedPath).verdict == .good && fm.fileExists(atPath: kept) && kept.hasSuffix("A003 (damaged).mov"),
                  "integrity: restore puts the clean copy in place and keeps the damaged one beside it")
        } else {
            check(false, "integrity: restore puts the clean copy in place and keeps the damaged one beside it")
        }
    }

    // MARK: - Builders


    private static func find(_ needle: [UInt8], in hay: [UInt8]) -> Int? {
        guard hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i] == needle[0] && Array(hay[i..<(i + needle.count)]) == needle { return i }
        return nil
    }

    enum Movie {
        struct Built { var bytes: [UInt8]; var frames: [(offset: Int, size: Int)] }

        /// A small but real movie: one video track, one frame per chunk.
        static func build(codec: String, frames n: Int, moovFirst: Bool) -> Built {
            let w = 1920, h = 1080
            var samples: [[UInt8]] = []
            for i in 0..<n {
                let size = 1500 + i * 37
                if codec == "apch" {
                    let head: [[UInt8]] = [be32(size), Array("icpf".utf8), be16(148), be16(0), Array("apl0".utf8), be16(w), be16(h)]
                    var s = cat(head)
                    while s.count < size { s.append(UInt8(truncatingIfNeeded: s.count &* 7 | 1)) }
                    samples.append(s)
                } else {
                    // Two NAL units: a small SEI, then a slice. Payload bytes are never zero.
                    let sei: [UInt8] = [0x06] + (0..<9).map { UInt8(truncatingIfNeeded: $0 * 11 + 3) }
                    var slice: [UInt8] = [0x65]
                    while slice.count < size - 8 - sei.count { slice.append(UInt8(truncatingIfNeeded: slice.count &* 7 | 1)) }
                    let nals: [[UInt8]] = [be32(sei.count), sei, be32(slice.count), slice]
                    samples.append(cat(nals))
                }
            }
            func moov(offsets: [Int]) -> [UInt8] {
                let e1: [[UInt8]] = [[UInt8](repeating: 0, count: 6), be16(1), [UInt8](repeating: 0, count: 16), be16(w), be16(h)]
                let e2: [[UInt8]] = [be32(0x0048_0000), be32(0x0048_0000), be32(0), be16(1), [UInt8](repeating: 0, count: 32), be16(24), be16(0xFFFF)]
                var entry = cat(e1) + cat(e2)
                if codec == "avc1" { entry += box("avcC", [1, 0x64, 0, 0x28, 0xFF, 0xE0, 0]) }
                let stsd = fullBox("stsd", be32(1) + box(codec, entry))
                let stts = fullBox("stts", cat([be32(1), be32(n), be32(1000)]))
                let stsc = fullBox("stsc", cat([be32(1), be32(1), be32(1), be32(1)]))
                let sizes: [UInt8] = samples.flatMap { be32($0.count) }
                let stsz = fullBox("stsz", cat([be32(0), be32(n), sizes]))
                let offs: [UInt8] = offsets.flatMap { be32($0) }
                let stco = fullBox("stco", cat([be32(n), offs]))
                let stbl = box("stbl", cat([stsd, stts, stsc, stsz, stco]))
                let dinf = box("dinf", fullBox("dref", be32(1) + fullBox("url ", flags: 1, [])))
                let vmhd = fullBox("vmhd", flags: 1, [UInt8](repeating: 0, count: 8))
                let minf = box("minf", cat([vmhd, dinf, stbl]))
                let mdhd = fullBox("mdhd", cat([be32(0), be32(0), be32(24000), be32(n * 1000), be16(0x55C4), be16(0)]))
                let hdlr = fullBox("hdlr", cat([be32(0), Array("vide".utf8), [UInt8](repeating: 0, count: 12), Array("Video\0".utf8)]))
                let tkhd = fullBox("tkhd", flags: 3, cat([be32(0), be32(0), be32(1), be32(0), be32(n * 1000),
                                                          [UInt8](repeating: 0, count: 52), be32(w << 16), be32(h << 16)]))
                let trak = box("trak", cat([tkhd, box("mdia", cat([mdhd, hdlr, minf]))]))
                let mvhd = fullBox("mvhd", cat([be32(0), be32(0), be32(24000), be32(n * 1000), [UInt8](repeating: 0, count: 80)]))
                return box("moov", cat([mvhd, trak]))
            }
            let ftyp = box("ftyp", cat([Array("qt  ".utf8), be32(0), Array("qt  ".utf8)]))
            let mdatPayload = samples.flatMap { $0 }
            let mdat = box("mdat", mdatPayload)
            var offsets: [Int] = []
            let firstSample = ftyp.count + (moovFirst ? moov(offsets: Array(repeating: 0, count: n)).count : 0) + 8
            var o = firstSample
            for s in samples { offsets.append(o); o += s.count }
            let index = moov(offsets: offsets)
            let bytes = moovFirst ? cat([ftyp, index, mdat]) : cat([ftyp, mdat, index])
            return Built(bytes: bytes, frames: zip(offsets, samples).map { ($0, $1.count) })
        }
    }

    enum MXF {
        static var secondKey = 0
        private static func key(_ last: [UInt8]) -> [UInt8] { [0x06, 0x0E, 0x2B, 0x34] + last }
        private static func klv(_ k: [UInt8], _ len: Int) -> [UInt8] {
            let size: [UInt8] = [0x83, UInt8(len >> 16 & 0xFF), UInt8(len >> 8 & 0xFF), UInt8(len & 0xFF)]
            let value: [UInt8] = (0..<len).map { UInt8(truncatingIfNeeded: $0 &* 5 | 1) }
            return cat([k, size, value])
        }
        static func build(footer: Bool) -> [UInt8] {
            let header = key([0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x02, 0x04, 0x00])
            let essence = key([0x01, 0x02, 0x01, 0x01, 0x0D, 0x01, 0x03, 0x01, 0x15, 0x01, 0x05, 0x01])
            let foot = key([0x02, 0x05, 0x01, 0x01, 0x0D, 0x01, 0x02, 0x01, 0x01, 0x04, 0x04, 0x00])
            var b = klv(header, 88)
            secondKey = b.count
            for _ in 0..<5 { b += klv(essence, 100_000) }
            if footer { b += klv(foot, 88) }
            return b
        }
    }

    /// A 64×64 test picture encoded as PNG or JPEG.
    private static func picture(type: String, size: Int = 64) -> [UInt8]? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // A gradient with fine detail, so the picture compresses like a real photo rather than to almost nothing.
        for y in 0..<size {
            for x in stride(from: 0, to: size, by: 4) {
                let n = CGFloat((x &* 7 &+ y &* 13) % 17) / 40
                ctx.setFillColor(CGColor(red: CGFloat(y) / CGFloat(size), green: 0.3 + n, blue: 1 - CGFloat(x) / CGFloat(size), alpha: 1))
                ctx.fill(CGRect(x: x, y: y, width: 4, height: 1))
            }
        }
        guard let image = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, type as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return [UInt8](data as Data)
    }

    private static func wave(seconds: Int) -> [UInt8] {
        let rate = 48_000, channels = 2, bits = 24
        let byteRate = rate * channels * bits / 8
        let audio = (0..<(byteRate * seconds)).map { UInt8(truncatingIfNeeded: $0 &* 29) }
        let fmt = cat([Array("fmt ".utf8), le32(16), le16(1), le16(channels), le32(rate), le32(byteRate), le16(channels * bits / 8), le16(bits)])
        let data = cat([Array("data".utf8), le32(audio.count), audio])
        return cat([Array("RIFF".utf8), le32(4 + fmt.count + data.count), Array("WAVE".utf8), fmt, data])
    }

    private static func deflate(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: input.count + input.count / 100 + 65_536)
        let n = input.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                compression_encode_buffer(dst.baseAddress!, dst.count, src.baseAddress!, src.count, nil, COMPRESSION_ZLIB)
            }
        }
        return Array(out.prefix(n))
    }

    private static func zipArchive(_ files: [(name: String, data: [UInt8], deflated: Bool)]) -> [UInt8] {
        var body: [UInt8] = []
        var central: [UInt8] = []
        for f in files {
            let crc = Int(CRC32.of(f.data))
            let packed = f.deflated ? deflate(f.data) : f.data
            let name = Array(f.name.utf8)
            let method = f.deflated ? 8 : 0
            let local = body.count
            let localHeader: [[UInt8]] = [[0x50, 0x4B, 0x03, 0x04], le16(20), le16(0), le16(method), le16(0), le16(0), le32(crc),
                                          le32(packed.count), le32(f.data.count), le16(name.count), le16(0), name, packed]
            body += cat(localHeader)
            let entry: [[UInt8]] = [[0x50, 0x4B, 0x01, 0x02], le16(20), le16(20), le16(0), le16(method), le16(0), le16(0), le32(crc),
                                    le32(packed.count), le32(f.data.count), le16(name.count), le16(0), le16(0), le16(0), le16(0),
                                    le32(0), le32(local), name]
            central += cat(entry)
        }
        let end: [[UInt8]] = [[0x50, 0x4B, 0x05, 0x06], le16(0), le16(0), le16(files.count), le16(files.count),
                              le32(central.count), le32(body.count), le16(0)]
        return cat([body, central, cat(end)])
    }

    private static func gzipFile(_ input: [UInt8]) -> [UInt8] {
        let parts: [[UInt8]] = [[0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x03], deflate(input), le32(Int(CRC32.of(input))), le32(input.count)]
        return cat(parts)
    }
}

// Byte builders for the test files.
private func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
private func le32(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v >> 16 & 0xFF), UInt8(v >> 24 & 0xFF)] }
private func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
private func cat(_ parts: [[UInt8]]) -> [UInt8] { parts.flatMap { $0 } }
private func box(_ type: String, _ payload: [UInt8]) -> [UInt8] { cat([be32(8 + payload.count), Array(type.utf8), payload]) }
private func fullBox(_ type: String, flags: Int = 0, _ payload: [UInt8]) -> [UInt8] {
    let head: [UInt8] = [0, UInt8(flags >> 16 & 0xFF), UInt8(flags >> 8 & 0xFF), UInt8(flags & 0xFF)]
    return box(type, cat([head, payload]))
}
