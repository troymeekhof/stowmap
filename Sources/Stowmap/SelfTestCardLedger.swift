import Foundation

// Self-test for card memory: a fake card offloaded with the real copy engine, recorded, then checked
// as it changes. Safe only when every file is verified on every destination and the copies are still there.

enum CardLedgerTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let root = base + "/ledger"
        func write(_ dir: String, _ rel: String, _ n: Int, seed: Int) {
            let path = dir + "/" + rel
            try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: path, contents: Data((0..<n).map { UInt8(truncatingIfNeeded: ($0 &+ seed) &* 151 &+ 3) }))
        }
        func volume(_ path: String, _ uuid: String?, _ name: String) -> LedgerVolume {
            LedgerVolume(root: path, uuid: uuid, name: name, typeLabel: CardType.sonyXAVC.label, noun: CardType.sonyXAVC.noun,
                         capacity: 64_000_000_000)
        }
        /// A real copy, then what the ledger would record from it.
        func offload(_ plan: TransferPlan, _ dests: [String], _ o: TransferOptions, _ vol: LedgerVolume) -> [LedgerRecord] {
            for d in dests { try? fm.createDirectory(atPath: d, withIntermediateDirectories: true) }
            let engine = TransferEngine(plan: plan, destinations: dests, options: o)
            engine.run()
            let job = LedgerJob(files: plan.entries.filter { $0.kind == .file }, manifests: engine.manifestRows,
                                destinations: dests.map { LedgerDestination(path: $0, volumeName: "", volumeUUID: nil) },
                                options: o, stopped: engine.snapshot().phase == .stopped, date: Date())
            return LedgerCore.records(job: job, volumeOf: { $0.hasPrefix(vol.root + "/") ? vol : nil })
        }
        func facts(_ dir: String) -> [CardFact] { LedgerCore.list(root: dir) ?? [] }

        // 1. A Sony-shaped card, offloaded to two drives with a name prefix.
        let card = root + "/A007"
        write(card, "PRIVATE/M4ROOT/CLIP/C0001.MP4", 40_000, seed: 1)
        write(card, "PRIVATE/M4ROOT/CLIP/C0002.MP4", 70_000, seed: 2)
        write(card, "PRIVATE/M4ROOT/MEDIAPRO.XML", 500, seed: 3)
        write(card, ".DS_Store", 5, seed: 4)
        let d1 = root + "/Footage", d2 = root + "/Backup"
        let vol = volume(card, "SELFTEST-A007", "A007")
        var o = TransferOptions(hash: .xxh64, verify: .destination, conflict: .skip)
        o.namePrefix = "A007_"
        let first = offload(TransferPlanner.build(sources: [card], options: o), [d1, d2], o, vol)
        check(first.count == 1 && first.first?.files.count == 3 && first.first?.offload.otherFiles == 0,
              "card memory records the 3 card files verified on both drives (got \(first.first?.files.count ?? -1))")
        check(first.first?.files["PRIVATE/M4ROOT/CLIP/C0001.MP4"]?.copies.first?.rel == "A007/PRIVATE/M4ROOT/CLIP/C0001.MP4",
              "card memory keeps paths from the card's root and the copy's path before the name prefix")
        check(LedgerCore.records(job: LedgerJob(files: [], manifests: [[]], destinations: [LedgerDestination(path: d1, volumeName: "", volumeUUID: nil)],
                                                options: o, stopped: false, date: Date()), volumeOf: { _ in vol }).isEmpty,
              "a job with no card files records nothing")
        var cards: [LedgerCard] = []
        for r in first { LedgerCore.merge(r, into: &cards) }

        var a = LedgerCore.assess(volume: vol, facts: facts(card), cards: cards)
        check(a.status == .safe && a.drives == 2 && a.fileCount == 3,
              "the same card is safe to format, on 2 drives (status \(a.status), drives \(a.drives), files \(a.fileCount))")
        check(a.headline.hasPrefix("A007 was offloaded and verified on 2 drives") && a.headline.hasSuffix("Safe to format."),
              "safe sentence reads plainly (\(a.headline))")

        // 2. A copy where one file fails verification: that file isn't counted.
        var bad = o
        bad.corruptForTest = "A007/PRIVATE/M4ROOT/MEDIAPRO.XML"
        let damaged = offload(TransferPlanner.build(sources: [card], options: bad), [root + "/Damaged"], bad, vol)
        check(damaged.first?.files.count == 2 && damaged.first?.offload.otherFiles == 1
              && damaged.first?.files["PRIVATE/M4ROOT/MEDIAPRO.XML"] == nil,
              "a file that didn't verify isn't remembered as offloaded")

        // 3. JSON round trip.
        let back = LedgerCore.encode(cards).map { LedgerCore.decode($0) } ?? []
        check(back.count == 1 && back[0].files.count == 3 && back[0].volumeUUID == "SELFTEST-A007"
              && back[0].offloads.first?.namePrefix == "A007_" && back[0].offloads.first?.verify == .destination
              && back[0].offloads.first?.destinations.count == 2,
              "card memory JSON round trip")
        check(LedgerCore.assess(volume: vol, facts: facts(card), cards: back).status == .safe, "the reloaded ledger still says safe")
        check(LedgerCore.decode(Data("not json".utf8)).isEmpty, "a damaged ledger file loads as empty")

        // 4. A card the ledger knows under a new ID (reformatted, or no ID at all).
        let renamed = LedgerCore.assess(volume: volume(card, "SELFTEST-NEW-ID", "A007"), facts: facts(card), cards: cards)
        check(renamed.matchedByName && renamed.status == .safe, "a new card ID with the same name and files is recognised (status \(renamed.status))")
        let noID = LedgerCore.assess(volume: volume(card, nil, "A007"), facts: facts(card), cards: cards)
        check(noID.matchedByName && noID.status == .safe, "a card with no ID is recognised by name and files")
        let otherName = LedgerCore.assess(volume: volume(card, "SELFTEST-OTHER", "A008"), facts: facts(card), cards: cards)
        check(otherName.status == .never && otherName.cardID == nil, "a different name with a new ID is a card it hasn't seen")

        // 5. An unplugged destination is counted from the ledger, and said so.
        var far = cards
        far[0].offloads[0].destinations[1] = LedgerDestination(path: "/Volumes/Stowmap Self-Test \(UUID().uuidString)/Jobs",
                                                               volumeName: "Archive 8TB", volumeUUID: "SELFTEST-ARCHIVE")
        check(!LedgerCore.isMounted(far[0].offloads[0].destinations[1]), "a drive that isn't plugged in reads as unplugged")
        a = LedgerCore.assess(volume: vol, facts: facts(card), cards: far)
        check(a.status == .safe && a.drives == 2 && a.unplugged == ["Archive 8TB"]
              && a.notes.contains("Archive 8TB isn't plugged in, so its copy wasn't re-checked."),
              "an unplugged drive still counts, with a note (status \(a.status), notes \(a.notes))")

        // 6. New files on the card: partly offloaded, then Offload New Files copies only those.
        write(card, "PRIVATE/M4ROOT/CLIP/C0003.MP4", 30_000, seed: 5)
        write(card, "PRIVATE/M4ROOT/CLIP/C0004.MP4", 20_000, seed: 6)
        a = LedgerCore.assess(volume: vol, facts: facts(card), cards: cards)
        check(a.status == .partly && a.newCount == 2 && a.newBytes == 50_000,
              "new files make it partly offloaded (status \(a.status), new \(a.newCount), \(a.newBytes) bytes)")
        check(a.headline.hasPrefix("A007: 2 new clips since the last offload on"), "partly sentence (\(a.headline))")
        if let made = LedgerCore.newFilesPlan(a, card: cards[0]) {
            check(made.plan.fileCount == 2 && made.plan.entries.allSatisfy { $0.rel.hasPrefix("A007/PRIVATE/M4ROOT/CLIP/C000") },
                  "new files follow the last offload's layout (\(made.plan.entries.map(\.rel)))")
            let o2 = LedgerCore.newFilesOptions(made.offload)
            check(o2.namePrefix == "A007_" && o2.verify == .destination && o2.hash == .xxh64, "new files use the last offload's settings")
            let second = offload(made.plan, made.offload.destinations.map(\.path), o2, vol)
            for r in second { LedgerCore.merge(r, into: &cards) }
            check(fm.fileExists(atPath: d2 + "/A007/PRIVATE/M4ROOT/CLIP/A007_C0003.MP4"), "new files land beside the earlier ones")
            a = LedgerCore.assess(volume: vol, facts: facts(card), cards: cards)
            check(a.status == .safe && cards.count == 1 && cards[0].offloads.count == 2 && cards[0].files.count == 5,
                  "two offloads of one card merge, and it's safe again (status \(a.status), offloads \(cards.first?.offloads.count ?? 0))")
        } else {
            check(false, "Offload New Files builds a plan")
        }

        // 7. A copy deleted from a destination that's plugged in: not safe, and which drive.
        let gone = d2 + "/A007/PRIVATE/M4ROOT/CLIP/A007_C0001.MP4"
        let aside = root + "/aside.mp4"
        try? fm.moveItem(atPath: gone, toPath: aside)
        a = LedgerCore.assess(volume: vol, facts: facts(card), cards: cards)
        check(a.status == .missingCopies && a.missing["Backup"] == 1 && a.headline.contains("missing from Backup"),
              "a missing copy means not safe (status \(a.status), \(a.headline))")
        try? fm.moveItem(atPath: aside, toPath: gone)
        check(LedgerCore.assess(volume: vol, facts: facts(card), cards: cards).status == .safe, "the copy back in place: safe again")

        // 8. A file on the card changed since the offload: warn.
        write(card, "PRIVATE/M4ROOT/CLIP/C0002.MP4", 70_001, seed: 2)
        a = LedgerCore.assess(volume: vol, facts: facts(card), cards: cards)
        check(a.status == .changed && a.changedCount == 1 && a.changed == ["PRIVATE/M4ROOT/CLIP/C0002.MP4"],
              "a changed file is a warning, not safe (status \(a.status))")

        // 9. Verify off: copied, but nothing counts as safely offloaded.
        let cardB = root + "/B001"
        write(cardB, "DCIM/100MSDCF/DSC00001.JPG", 9_000, seed: 7)
        write(cardB, "DCIM/100MSDCF/DSC00002.JPG", 9_500, seed: 8)
        let volB = volume(cardB, "SELFTEST-B001", "B001")
        let off = TransferOptions(hash: .xxh64, verify: .off, conflict: .skip)
        let unverified = offload(TransferPlanner.build(sources: [cardB], options: off), [root + "/Unverified"], off, volB)
        check(unverified.count == 1 && unverified.first?.files.isEmpty == true && unverified.first?.offload.otherFiles == 2,
              "a copy with verify off records the offload but no safe files")
        for r in unverified { LedgerCore.merge(r, into: &cards) }
        a = LedgerCore.assess(volume: volB, facts: facts(cardB), cards: cards)
        check(a.status != .safe && a.newCount == 2, "a card copied with verify off isn't safe to format (status \(a.status))")

        // 10. A reformatted card with the old name and different files isn't mistaken for the old one.
        let reformatted = LedgerCore.assess(volume: volume(cardB, "SELFTEST-REFORMAT", "A007"), facts: facts(cardB), cards: cards)
        check(reformatted.status == .never, "same name, new ID, different files: treated as not offloaded")
        check(LedgerCore.sameFile(size: 5, mtime: 1000, size: 5, mtime: 1000 + 3600) && !LedgerCore.sameFile(size: 5, mtime: 1000, size: 5, mtime: 1100),
              "dates match through a time zone shift but not a real change")
        check(LedgerCore.cardVolume(containing: base) == nil, "a folder on the startup disk is never recorded as a card")
    }
}
