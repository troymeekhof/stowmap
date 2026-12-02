import Foundation

// Self-test for offload presets: card detection on folder trees, subfolder templates, preset JSON,
// matching rules, and an offload-shaped copy (a card's contents into a new folder).

enum PresetTests {
    static func run(base: String, check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let cards = base + "/cards"
        func make(_ card: String, _ rels: [String]) -> String {
            let root = cards + "/" + card
            try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
            for rel in rels {
                let path = root + "/" + rel
                if rel.hasSuffix("/") {
                    try? fm.createDirectory(atPath: path, withIntermediateDirectories: true)
                } else {
                    try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    fm.createFile(atPath: path, contents: Data((0..<64).map { UInt8(truncatingIfNeeded: $0 &* 7) }))
                }
            }
            return root
        }

        // 1. Card detection.
        let trees: [(String, [String], CardType?)] = [
            ("sony", ["PRIVATE/M4ROOT/CLIP/C0001.MP4", "PRIVATE/M4ROOT/MEDIAPRO.XML"], .sonyXAVC),
            ("sonyStills", ["DCIM/100MSDCF/DSC00001.JPG", "PRIVATE/M4ROOT/CLIP/C0002.MP4"], .sonyXAVC),
            ("xdcam", ["XDROOT/Clip/C0001.MXF"], .sonyXDCAM),
            ("canon", ["CONTENTS/CLIPS001/A001C001_220101AB_CANON.MXF"], .canonCinema),
            ("pana", ["PRIVATE/PANA_GRP/001RAQAM/", "PRIVATE/AVCHD/BDMV/STREAM/00000.MTS"], .panasonic),
            ("p2", ["CONTENTS/VIDEO/0001AB.MXF", "CONTENTS/CLIP/0001AB.XML"], .panasonic),
            ("avchd", ["PRIVATE/AVCHD/BDMV/STREAM/00000.MTS"], .avchd),
            ("braw", ["A001_08241234_C001.braw"], .blackmagic),
            ("red", ["A001_C001_0824AB.RDM/A001_C001_0824AB.RDC/A001_C001_0824AB_001.R3D"], .red),
            ("arri", ["A001R1AB/A001C001_220101_R1AB.mxf"], .arri),
            ("atomos", ["ATOMOS_0001.mov"], .atomos),
            ("dji", ["DCIM/100MEDIA/DJI_0001.MP4"], .dji),
            ("djiNew", ["DCIM/DJI_001/DJI_20260101_0001_D.MP4"], .dji),
            ("gopro", ["DCIM/100GOPRO/GX010001.MP4", "MISC/version.txt"], .gopro),
            ("stills", ["DCIM/100CANON/IMG_0001.JPG"], .dcim),
            ("plain", ["Documents/notes.txt"], nil),
            ("empty", [], nil),
        ]
        for (name, rels, want) in trees {
            let root = make(name, rels)
            let got = CardDetect.detect(root: root)
            check(got == want, "card detection: \(name) is \(want?.label ?? "not a card") (got \(got?.label ?? "nil"))")
        }
        check(CardType.sonyXAVC.label == "Sony card (XAVC)" && CardType.sonyXAVC.noun == "Sony card", "card labels read naturally")
        check(!CardDetect.isCardVolume(URL(fileURLWithPath: "/")), "the startup disk is never a card")
        check(!CardDetect.isCardVolume(URL(fileURLWithPath: base)), "a folder on the startup disk is never a card")

        // 2. Subfolder templates.
        var parts = DateComponents()
        parts.year = 2026; parts.month = 3; parts.day = 7; parts.hour = 12
        let date = Calendar.current.date(from: parts) ?? Date()
        check(OffloadTemplate.reel(prefix: "A", number: 7) == "A007", "reel A007")
        check(OffloadTemplate.reel(prefix: "B", number: 12) == "B012", "reel B012")
        check(OffloadTemplate.reel(prefix: "", number: 3) == "003", "reel with no prefix")
        check(OffloadTemplate.reel(prefix: "C", number: 1234) == "C1234", "reel past 999 keeps every digit")
        func expand(_ t: String, card: String = "SD_CARD") -> String {
            OffloadTemplate.expand(t, date: date, card: card, preset: "Shoot day", reel: "A007")
        }
        check(expand("{date}_{n}") == "2026-03-07_A007", "template {date}_{n} (got \(expand("{date}_{n}")))")
        check(expand("{preset}/{card}/{n}", card: "SD/1:2") == "Shoot day/SD-1-2/A007",
              "template with nested folders and an awkward card name (got \(expand("{preset}/{card}/{n}", card: "SD/1:2")))")
        check(expand("../{card}") == "SD_CARD", "template can't climb out of the destination (got \(expand("../{card}")))")
        check(expand("/{n}//") == "A007", "template drops empty parts")
        check(expand("") == "", "empty template")
        check(expand("Day 1 {card}") == "Day 1 SD_CARD", "plain words stay as typed")

        var preset = OffloadPreset(name: "Shoot day")
        preset.subfolder = "{date}_{n}"
        preset.reelPrefix = "A"
        preset.nextReel = 7
        check(preset.reel() == "A007" && preset.usesReel, "preset reel label")
        check(preset.folder(card: "X", date: date) == "2026-03-07_A007", "preset folder for the next card")

        // 3. JSON round trip, including the copy settings.
        preset.match = CardMatch(cardType: .sonyXAVC, nameRule: .startsWith, name: "A0")
        preset.destinations = ["/Volumes/Footage SSD/Jobs", "/Volumes/Backup/Jobs"]
        preset.options = TransferOptions(hash: .sha256, verify: .both, conflict: .keepBoth, includeHidden: false,
                                         skipClutter: true, writeLists: false)
        preset.options.report = true
        preset.options.namePrefix = "A001_"
        preset.options.proxies = ProxySettings(enabled: true, size: .hd720, codec: .h264)
        preset.autoStart = true
        preset.ejectWhenVerified = false
        let data = PresetStore.encode([preset])
        let back = data.map { PresetStore.decode($0) } ?? []
        if let b = back.first, back.count == 1 {
            check(b.id == preset.id && b.name == "Shoot day" && b.destinations == preset.destinations
                  && b.subfolder == preset.subfolder && b.reelPrefix == "A" && b.nextReel == 7
                  && b.autoStart && !b.ejectWhenVerified, "preset JSON round trip: preset fields")
            check(b.match.cardType == .sonyXAVC && b.match.nameRule == .startsWith && b.match.name == "A0",
                  "preset JSON round trip: card match")
            let o = b.options
            check(o.hash == .sha256 && o.verify == .both && o.conflict == .keepBoth && !o.includeHidden && !o.writeLists
                  && o.report && o.namePrefix == "A001_" && o.proxies == preset.options.proxies,
                  "preset JSON round trip: copy settings, report, name prefix and proxies")
        } else {
            check(false, "preset JSON round trip")
        }
        let old = PresetStore.decode(Data(#"[{"name":"Old","autoStart":true}]"#.utf8))
        check(old.count == 1 && old[0].name == "Old" && old[0].autoStart && old[0].ejectWhenVerified
              && old[0].destinations.isEmpty && old[0].nextReel == 1 && old[0].options.verify == .destination,
              "an older preset file with missing fields still loads")
        check(PresetStore.decode(Data("not json".utf8)).isEmpty, "a damaged preset file loads as no presets")

        // 4. Matching rules.
        let any = CardMatch()
        check(any.matches(volumeName: "A007", card: .sonyXAVC), "any camera card matches a Sony card")
        check(!any.matches(volumeName: "Untitled", card: nil), "any camera card ignores an ordinary drive")
        check(!CardMatch(cardType: .sonyXAVC).matches(volumeName: "A007", card: .canonCinema), "Sony preset skips a Canon card")
        check(CardMatch(cardType: .sonyXAVC).matches(volumeName: "A007", card: .sonyXAVC), "Sony preset takes a Sony card")
        check(CardMatch(name: "a0").matches(volumeName: "A007", card: nil), "name contains, any case, any drive")
        check(CardMatch(nameRule: .startsWith, name: "007").matches(volumeName: "A007", card: nil) == false, "starts with is anchored")
        check(CardMatch(nameRule: .startsWith, name: "a0").matches(volumeName: "A007", card: nil), "starts with matches")
        check(CardMatch(cardType: .dji, name: "mini").matches(volumeName: "DJI MINI", card: .dji), "type and name together")
        check(!CardMatch(cardType: .dji, name: "mini").matches(volumeName: "DJI MINI", card: .gopro), "type and name: wrong type")
        check(CardMatch(name: "   ").matches(volumeName: "X", card: nil) == false, "a blank name pattern counts as no pattern")

        // 5. An offload-shaped copy: the card's contents go into the new folder on each drive.
        let card = cards + "/sony"
        let d1 = base + "/offload1", d2 = base + "/offload2"
        let sub = preset.folder(card: "sony", date: date)
        let targets = [d1 + "/" + sub, d2 + "/" + sub]
        for t in targets { try? fm.createDirectory(atPath: t, withIntermediateDirectories: true) }
        let o = TransferOptions(hash: .xxh64, verify: .destination, conflict: .skip)
        let kids = ((try? fm.contentsOfDirectory(atPath: card)) ?? []).filter { !TransferPlanner.skips($0, o) }.sorted()
        let plan = TransferPlanner.build(sources: kids.map { card + "/" + $0 }, options: o)
        let engine = TransferEngine(plan: plan, destinations: targets, options: o)
        engine.run()
        let s = engine.snapshot()
        check(s.phase == .finished && s.problems.isEmpty && s.good == 2 && s.destDead.allSatisfy { $0 == nil },
              "offload copy verifies every card file on both drives (good \(s.good), problems \(s.problems.count))")
        check(targets.allSatisfy { fm.contentsEqual(atPath: card + "/PRIVATE/M4ROOT/CLIP/C0001.MP4",
                                                    andPath: $0 + "/PRIVATE/M4ROOT/CLIP/C0001.MP4") },
              "offload lands the card's folders inside \(sub) on each drive")
        check(!fm.fileExists(atPath: d1 + "/" + sub + "/sony"), "offload doesn't add an extra card-name folder")
        check(OffloadAutomation.driveName("/Volumes/Footage SSD/Jobs") == "Footage SSD"
              && OffloadAutomation.list(["A", "B", "C"]) == "A, B and C", "drive names and lists for messages")
    }
}
