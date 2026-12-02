import Foundation

// `Stowmap --selftest` exercises the checksum and copy code against real files in a temporary
// folder and exits non-zero if anything is wrong. The build runs it before a release is published.

enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ ok: Bool, _ name: String) {
            print((ok ? "PASS  " : "FAIL  ") + name)
            if !ok { failures += 1 }
        }
        func pattern(_ n: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) } }
        func xx(_ bytes: [UInt8], _ chunks: [Int]) -> String {
            var h = XXH64()
            var i = 0, c = 0
            while i < bytes.count {
                let take = min(chunks[c % chunks.count], bytes.count - i)
                bytes[i..<(i + take)].withUnsafeBytes { h.update($0) }
                i += take
                c += 1
            }
            return h.hex()
        }

        // 1. Checksums against known answers (from the reference xxHash and MD5 implementations).
        let vectors: [(Int, String)] = [(0, "ef46db3751d8e999"), (3, "56e6957632a487f9"), (32, "8d57d6a4671cc43d"),
                                        (33, "62c9fd21ed857664"), (1000, "99594f4828043d35")]
        for (n, want) in vectors {
            check(xx(pattern(n), [1 << 20]) == want, "xxHash64 of \(n) bytes")
            check(xx(pattern(n), [5, 1, 40, 13, 200, 7]) == want, "xxHash64 of \(n) bytes, fed in odd pieces")
        }
        check(xx(Array("abc".utf8), [3]) == "44bc2cf5ad770999", "xxHash64 of \"abc\"")
        var md5 = FileHasher(.md5)
        pattern(1000).withUnsafeBytes { md5.update($0) }
        check(md5.hex() == "2b1e78d5765de9e10495a01412a1cf22", "MD5 of 1000 bytes")

        // 2. A small project tree with awkward sizes: empty, one byte, just over a stripe, over a chunk.
        let fm = FileManager.default
        let base = NSTemporaryDirectory() + "stowmap-selftest-" + UUID().uuidString
        let proj = base + "/src/Proj"
        defer { try? fm.removeItem(atPath: base) }
        func write(_ rel: String, _ n: Int, seed: Int = 0) {
            let path = proj + "/" + rel
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            let bytes = (0..<n).map { UInt8(truncatingIfNeeded: ($0 &+ seed) &* 131 &+ 17) }
            fm.createFile(atPath: path, contents: Data(bytes))
        }
        write("a.bin", 0)
        write("b.bin", 1)
        write("c.bin", 33)
        write("big.bin", 9 * 1024 * 1024 + 3, seed: 5)
        write("sub/d.bin", 100_000, seed: 9)
        write(".hidden", 10)
        write(".DS_Store", 5)
        try? fm.createDirectory(atPath: proj + "/empty", withIntermediateDirectories: true)
        try? fm.createSymbolicLink(atPath: proj + "/link", withDestinationPath: "b.bin")
        let files = ["a.bin", "b.bin", "c.bin", "big.bin", "sub/d.bin", ".hidden"]
        let d1 = base + "/d1", d2 = base + "/d2", d3 = base + "/d3", d4 = base + "/d4"
        for d in [d1, d2, d3, d4] { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }

        func copy(_ dests: [String], _ o: TransferOptions) -> TransferSnapshot {
            let plan = TransferPlanner.build(sources: [proj], options: o)
            let engine = TransferEngine(plan: plan, destinations: dests, options: o)
            engine.run()
            return engine.snapshot()
        }
        func same(_ dest: String, _ rel: String) -> Bool { fm.contentsEqual(atPath: proj + "/" + rel, andPath: dest + "/Proj/" + rel) }
        func leftovers(_ dest: String) -> Int {
            (fm.enumerator(atPath: dest)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".stowmap-partial") }.count
        }

        // 3. Copy to two destinations, verifying source and destination.
        var o = TransferOptions(hash: .xxh64, verify: .both, conflict: .skip)
        var s = copy([d1, d2], o)
        check(s.phase == .finished, "copy finishes")
        check(s.filesDone == files.count, "copies \(files.count) files and skips .DS_Store (did \(s.filesDone))")
        check(s.problems.isEmpty && s.good == files.count, "every file verified on both destinations")
        check(files.allSatisfy { same(d1, $0) && same(d2, $0) }, "copies are byte-for-byte the same as the source")
        check(!fm.fileExists(atPath: d1 + "/Proj/.DS_Store"), ".DS_Store is not copied")
        check(fm.fileExists(atPath: d2 + "/Proj/empty"), "empty folders are kept")
        check((try? fm.destinationOfSymbolicLink(atPath: d1 + "/Proj/link")) == "b.bin", "symbolic links are kept as links")
        check(leftovers(d1) == 0 && leftovers(d2) == 0, "no partial files are left behind")
        check(s.fraction > 0.999, "progress ends at 100% (\(s.fraction))")
        check(s.listPaths.count == 4, "a checksum list and an MHL are written in each destination (\(s.listPaths.count))")
        let bigHash = FileHasher.hashFile(proj + "/big.bin", kind: .xxh64) ?? "?"
        let listText = s.listPaths.first(where: { $0.hasSuffix(".xxh64") }).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        check(listText.contains("\(bigHash)  Proj/big.bin"), "the checksum list holds the right checksum for the big file")
        let mhl = s.listPaths.first(where: { $0.hasSuffix(".mhl") }).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        check(mhl.contains("<xxhash64be>\(bigHash)</xxhash64be>") && mhl.contains("<hashlist version=\"1.1\">"), "the MHL holds it too")

        // 4. Copy again: nothing is rewritten, everything is recognised as already there.
        s = copy([d1], o)
        check(s.problems.isEmpty && s.alreadyThere == files.count, "a second run finds every file already there and identical")

        // 5. A copy that reads back differently is caught.
        o.corruptForTest = "Proj/big.bin"
        s = copy([d3], o)
        o.corruptForTest = nil
        check(s.problems.count == 1 && s.problems.first?.states.first == .mismatch, "a damaged copy is reported as a checksum mismatch")

        // 6. An existing, different file is reported and left alone under Skip…
        let changed = Data((0..<33).map { _ in UInt8(0xAA) })
        fm.createFile(atPath: d1 + "/Proj/c.bin", contents: changed)
        s = copy([d1], o)
        check(s.problems.count == 1 && s.problems.first?.states.first == .existsDifferent, "an existing, different file is flagged")
        check(fm.contents(atPath: d1 + "/Proj/c.bin") == changed, "…and is not touched")

        // 7. …kept alongside under Keep both…
        o.conflict = .keepBoth
        s = copy([d1], o)
        check(fm.contents(atPath: d1 + "/Proj/c.bin") == changed && fm.contentsEqual(atPath: proj + "/c.bin", andPath: d1 + "/Proj/c 2.bin"),
              "Keep both writes the new file beside the old one")

        // 8. …and replaced only under Replace.
        o.conflict = .replace
        s = copy([d1], o)
        check(s.problems.isEmpty && same(d1, "c.bin"), "Replace overwrites it with a verified copy")

        // 9. MD5 and SHA-256 runs verify too.
        for kind in [HashKind.md5, .sha256] {
            let r = copy([d4], TransferOptions(hash: kind, verify: .destination, conflict: .replace))
            check(r.problems.isEmpty && r.good == files.count, "\(kind.title) copy verifies")
        }

        // 9b. A file name prefix: every file at every depth gets it (folders and hidden files don't), and the
        //     prefixed names are what gets verified, listed and recognised on a second run.
        check(NamePrefix.clean(" A0/0:1_\n") == "A001_", "a name prefix loses slashes, colons and line breaks")
        check(NamePrefix.apply("X_", to: "Proj/sub/d.bin") == "Proj/sub/X_d.bin" && NamePrefix.apply("X_", to: "a.bin") == "X_a.bin"
              && NamePrefix.apply("X_", to: "Proj/.hidden") == "Proj/.hidden" && NamePrefix.apply("", to: "a.bin") == "a.bin",
              "a name prefix goes on the file name only")
        check(NamePrefix.looksLikeCameraName("C0001.MP4") && NamePrefix.looksLikeCameraName("A001C003_230101_R1AB.mov")
              && !NamePrefix.looksLikeCameraName("notes.txt"), "camera clip names are recognised")
        let d5 = base + "/d5"
        try? fm.createDirectory(atPath: d5, withIntermediateDirectories: true)
        var po = TransferOptions(hash: .xxh64, verify: .destination, conflict: .skip)
        po.namePrefix = "X_"
        var ps = copy([d5], po)
        let prefixed = ["X_a.bin", "X_b.bin", "X_c.bin", "X_big.bin", "sub/X_d.bin", ".hidden"]
        check(ps.problems.isEmpty && ps.good == files.count, "a copy with a name prefix verifies every file")
        check(zip(files, prefixed).allSatisfy { fm.contentsEqual(atPath: proj + "/" + $0.0, andPath: d5 + "/Proj/" + $0.1) },
              "every file lands with the prefix, at every depth")
        check(!fm.fileExists(atPath: d5 + "/Proj/a.bin") && !fm.fileExists(atPath: d5 + "/Proj/sub/d.bin")
              && fm.fileExists(atPath: d5 + "/Proj/sub") && !fm.fileExists(atPath: d5 + "/X_Proj"),
              "folder names are kept and no unprefixed copies are written")
        let pList = ps.listPaths.first(where: { $0.hasSuffix(".xxh64") }).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        let pMHL = ps.listPaths.first(where: { $0.hasSuffix(".mhl") }).flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
        check(pList.contains("\(bigHash)  Proj/X_big.bin") && pMHL.contains("<file>Proj/X_big.bin</file>"),
              "the checksum list and MHL name the prefixed files")
        check(ps.recent.contains(where: { $0.rel == "Proj/sub/X_d.bin" }), "results show the prefixed name")
        ps = copy([d5], po)
        check(ps.problems.isEmpty && ps.alreadyThere == files.count, "a second prefixed run finds every file already there")
        po.conflict = .keepBoth
        ps = copy([d5], po)
        check(ps.problems.isEmpty && fm.contentsEqual(atPath: proj + "/c.bin", andPath: d5 + "/Proj/X_c 2.bin"),
              "Keep both works with prefixed names")

        // 10. Check a copy: complete, then with a missing, a short, an extra and a silently changed file.
        let cmp = TransferOptions()
        var r = CompareJob().run(original: proj, copy: d2 + "/Proj", full: true, options: cmp)
        check(r.isComplete && r.matched == files.count && r.extra.isEmpty, "a good copy checks as complete")
        try? fm.removeItem(atPath: d2 + "/Proj/sub/d.bin")
        if let h = FileHandle(forWritingAtPath: d2 + "/Proj/big.bin") { h.truncateFile(atOffset: 9 * 1024 * 1024); h.closeFile() }
        fm.createFile(atPath: d2 + "/Proj/extra.txt", contents: Data("x".utf8))
        fm.createFile(atPath: d2 + "/Proj/c.bin", contents: changed)
        r = CompareJob().run(original: proj, copy: d2 + "/Proj", full: false, options: cmp)
        check(r.missing.count == 1 && r.different.count == 1 && r.extra.count == 1, "quick check finds the missing, short and extra files")
        r = CompareJob().run(original: proj, copy: d2 + "/Proj", full: true, options: cmp)
        check(r.missing.count == 1 && r.different.count == 2 && r.extra.count == 1, "full check also finds the file changed without changing size")

        // 10b. The parallel listing used by copies and checks: every file, at its real size, plus the link.
        let listed = TransferPlanner.contents(of: proj, options: cmp)
        let sizesRight = listed.entries.filter { $0.kind == .file }.allSatisfy { e in
            ((try? fm.attributesOfItem(atPath: e.source))?[.size] as? NSNumber)?.int64Value == e.size
        }
        let hasLink = listed.entries.contains(where: { $0.kind == .symlink && $0.rel == "link" })
        check(listed.fileCount == files.count && sizesRight && hasLink, "the fast listing has every file at its real size")
        let viaBuild = TransferPlanner.build(sources: [proj], options: cmp)
        check(viaBuild.fileCount == files.count && viaBuild.totalBytes == listed.totalBytes, "copy planning and folder listing agree")

        // 10c. Two paths on one drive name the same device, so jobs there take turns.
        let keyA = Hardware.deviceKey(forPath: proj), keyB = Hardware.deviceKey(forPath: d1)
        check(!keyA.isEmpty && keyA == keyB, "two folders on one drive count as the same device (\(keyA))")

        // 11. The fast folder listing used for network shares must agree with the classic one.
        func listing(_ path: String, bulk: Bool) -> [String: String]? {
            guard let dir = opendir(path) else { return nil }
            defer { closedir(dir) }
            let entries = bulk ? DirLister.bulk(fd: dirfd(dir)) : DirLister.classic(dir: dir, fd: dirfd(dir))
            guard let entries else { return nil }
            var map: [String: String] = [:]
            for e in entries { map[e.name] = "\(e.isDirectory ? "d" : (e.isRegular ? "f" : "o")) \(e.isRegular ? e.length : 0) \(e.isRegular ? e.allocated : 0) \(e.ino)" }
            return map
        }
        for folder in [proj, proj + "/sub", d1 + "/Proj"] {
            let fast = listing(folder, bulk: true)
            let slow = listing(folder, bulk: false)
            check(fast != nil && fast == slow, "fast folder listing matches the classic one for \((folder as NSString).lastPathComponent)")
            if fast != slow { print("      fast: \(String(describing: fast))\n      slow: \(String(describing: slow))") }
        }

        // 11. Hardware lookup must not crash; what it reports is informational.
        if let c = Hardware.expected(forPath: base) { print("INFO  this disk looks like \(c.label), about \(Int(c.mbps)) MB/s") }
        else { print("INFO  this disk's class could not be determined") }

        // 12. The offload report (PDF), with a real movie when this Mac can write one.
        ReportTests.run(base: base, check: check)

        // 13. Integrity checks on real files of each kind, good and damaged.
        IntegrityTests.run(base: base, check: check)

        // 13. Test Drive: a tiny speed test that leaves nothing behind, and diskutil health parsing.
        DriveCheckTests.run(base: base, check: check)
        // 14. Offload presets: card detection, folder templates, preset files, matching.
        PresetTests.run(base: base, check: check)
        // 15. Proxies for DaVinci Resolve: Proxy/<name>.mov with the clip's timecode, length and sound.
        ProxyTests.run(base: base, check: check)
        // 16. The integrity report (PDF).
        IntegrityReportTests.run(base: base, check: check)
        // 17. Card memory: offloaded cards remembered; safe to format only when every file is verified everywhere.
        CardLedgerTests.run(base: base, check: check)
        // 18. JPEGs from raw photos: develop, size, metadata, naming that never overwrites, listing.
        PhotoTests.run(base: base, check: check)
        // 19. Camera metadata: sidecars (Sony, Canon, P2, DJI, Blackmagic), metadata keys, EXIF, clip names.
        CameraMetaTests.run(base: base, check: check)
        // 20. The look (log → Rec.709, .cube LUTs) used by contact sheets and dailies.
        LookTests.run(base: base, check: check)
        // 21. Dailies: H.264 review copies with the look and burn-ins.
        DailiesTests.run(base: base, check: check)

        print(failures == 0 ? "SELF-TEST PASSED" : "SELF-TEST FAILED: \(failures)")
        return failures == 0 ? 0 : 1
    }
}
