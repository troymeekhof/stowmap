import Foundation
import AppKit

// Card memory: every card (or other removable/external source drive) Stowmap offloads is remembered,
// with the files that were verified on every destination. When the card comes back, Stowmap says
// whether it's safe to format, how many files are new since the last offload, or that it was never
// offloaded. Kept in ~/Library/Application Support/Stowmap/CardLedger.json.
//
// "Safe to format" only when every file on the card was verified (verify not off) on every destination
// of an offload, and the copies are still there on every destination that can be checked right now.

// MARK: - Saved records

/// A folder files were copied into.
struct LedgerDestination: Codable, Equatable, Sendable {
    var path: String
    var volumeName: String
    var volumeUUID: String?

    /// "Archive 8TB"
    var displayName: String { volumeName.isEmpty ? OffloadAutomation.driveName(path) : volumeName }
    /// Two folders on the same drive are one drive.
    var driveKey: String { volumeUUID ?? OffloadAutomation.driveName(path) }
}

/// One copy job that read from the card.
struct LedgerOffload: Codable, Identifiable, Sendable {
    var number: Int                    // 1, 2, 3… within the card; files point at it
    var date: Date
    var destinations: [LedgerDestination]
    var hash: HashKind
    var verify: VerifyMode
    var namePrefix: String
    var verifiedFiles: Int             // files on this card verified on every destination
    var verifiedBytes: Int64
    var otherFiles: Int                // files on this card it copied but didn't verify everywhere
    var stopped: Bool
    var id: Int { number }
}

/// Where one offload put a file: `rel` is its path under each destination before any name prefix.
struct LedgerCopy: Codable, Equatable, Sendable {
    var n: Int                         // LedgerOffload.number
    var rel: String
    var hash: String?
}

struct LedgerFile: Codable, Sendable {
    var size: Int64
    var mtime: Int64                   // seconds since 1970
    var copies: [LedgerCopy]
}

struct LedgerCard: Codable, Identifiable, Sendable {
    var id = UUID()
    var volumeUUID: String?
    var name: String
    var typeLabel: String?
    var capacity: Int64
    var lastOffload: Date
    var offloads: [LedgerOffload]
    var files: [String: LedgerFile]    // by path from the card's root

    var verifiedBytes: Int64 { files.values.reduce(0) { $0 + $1.size } }
}

/// A card as it's plugged in now.
struct LedgerVolume: Sendable {
    var root: String                   // /Volumes/A007
    var uuid: String?
    var name: String
    var typeLabel: String?
    var noun: String?                  // "Sony card"
    var capacity: Int64
}

/// One file on the card now.
struct CardFact: Sendable {
    let rel: String
    let size: Int64
    let mtime: Int64
}

/// What a finished copy job tells the ledger.
struct LedgerJob: Sendable {
    var files: [PlanEntry]
    var manifests: [[(rel: String, size: Int64, hash: String, modified: Date)]]   // per destination, as the engine kept them
    var destinations: [LedgerDestination]
    var options: TransferOptions
    var stopped: Bool
    var date: Date
}

/// One card's part of a finished job, before it's merged into the ledger.
struct LedgerRecord: Sendable {
    var volume: LedgerVolume
    var offload: LedgerOffload
    var files: [String: LedgerFile]    // copies carry n = 0 until merged
}

// MARK: - A card checked against the ledger

struct CardCheck: Identifiable, Sendable {
    enum Status: Sendable, Equatable { case safe, partly, never, changed, missingCopies, empty }

    var volumePath: String
    var volumeName: String
    var noun: String?
    var cardID: UUID?
    var matchedByName = false          // the card's ID changed (reformatted); recognised by its files
    var fileCount = 0
    var newFiles: [CardFact] = []
    var newBytes: Int64 = 0
    var changed: [String] = []         // up to 20 paths, for the details
    var changedCount = 0
    var drives = 0                     // the fewest drives any file is verified on
    var driveNames: [String] = []
    var unplugged: [String] = []       // drives that aren't plugged in, so their copies weren't re-checked
    var missing: [String: Int] = [:]   // drive → copies that are gone
    var notRechecked = 0               // copies left unchecked because the check ran out of time
    var lastDate: Date?
    var status: Status = .never

    var id: String { volumePath }
    var newCount: Int { newFiles.count }

    // MARK: words

    static func day(_ d: Date) -> String {
        let f = DateFormatter()
        let thisYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        f.setLocalizedDateFormatFromTemplate(thisYear ? "MMMd" : "MMMdyyyy")
        return f.string(from: d)
    }

    private static let clipExtensions: Set<String> = ["mp4", "mov", "mxf", "braw", "r3d", "ari", "mts", "m2ts",
                                                      "avi", "insv", "crm", "mkv"]

    /// "clips" when every new file is a video clip, "files" otherwise.
    private var newNoun: String {
        let clips = !newFiles.isEmpty && newFiles.allSatisfy {
            Self.clipExtensions.contains(($0.rel as NSString).pathExtension.lowercased())
        }
        let one = newCount == 1
        return clips ? (one ? "clip" : "clips") : (one ? "file" : "files")
    }

    private var drivesText: String { "\(drives) drive\(drives == 1 ? "" : "s")" }
    private var since: String { lastDate.map { " since the last offload on " + Self.day($0) } ?? "" }

    /// The main sentence.
    var headline: String {
        let n = volumeName
        switch status {
        case .safe:
            let on = lastDate.map { " on " + Self.day($0) } ?? ""
            return "\(n) was offloaded and verified on \(drivesText)\(on). Safe to format."
        case .partly:
            return "\(n): \(Fmt.count(newCount)) new \(newNoun)\(since)."
        case .never:
            return "\(n) hasn't been offloaded yet."
        case .changed:
            let what = changedCount == 1 ? "1 file has" : "\(Fmt.count(changedCount)) files have"
            return "\(n): \(what) changed\(since). Don't format it yet."
        case .missingCopies:
            let total = missing.values.reduce(0, +)
            let drives = OffloadAutomation.list(missing.keys.sorted())
            return "\(n) isn't safe to format. \(Fmt.count(total)) cop\(total == 1 ? "y is" : "ies are") missing from \(drives)."
        case .empty:
            return "\(n) is empty."
        }
    }

    /// Smaller lines under the headline.
    var notes: [String] {
        var out: [String] = []
        if status == .changed || status == .missingCopies, newCount > 0 {
            out.append("\(Fmt.count(newCount)) new \(newNoun) haven't been offloaded either.")
        }
        if status == .partly || status == .changed {
            if drives > 0 { out.append("Everything else is verified on \(drivesText).") }
        }
        if status == .missingCopies && !driveNames.isEmpty && drives > 0 {
            out.append("The rest is verified on \(drivesText).")
        }
        if !unplugged.isEmpty {
            let one = unplugged.count == 1
            out.append("\(OffloadAutomation.list(unplugged)) \(one ? "isn't" : "aren't") plugged in, so \(one ? "its copy wasn't" : "their copies weren't") re-checked.")
        }
        if notRechecked > 0 {
            out.append("\(Fmt.count(notRechecked)) cop\(notRechecked == 1 ? "y wasn't" : "ies weren't") re-checked in time; they're counted from the last offload.")
        }
        if matchedByName { out.append("Recognised by its files; the card's ID is new.") }
        return out
    }

    /// The short word for the sidebar row.
    var badge: String {
        switch status {
        case .safe: return "Offloaded"
        case .partly: return "\(Fmt.count(newCount)) new"
        case .never: return "Not offloaded"
        case .changed: return "Changed"
        case .missingCopies: return "Copies missing"
        case .empty: return ""
        }
    }

    /// The notification on mount.
    var notification: String? {
        let n = volumeName
        switch status {
        case .safe: return "\(n) is offloaded and verified on \(drivesText). Safe to format."
        case .partly: return "\(n) has \(Fmt.count(newCount)) \(newNoun) that haven't been offloaded."
        case .never: return "\(n) hasn't been offloaded yet."
        case .changed, .missingCopies: return headline
        case .empty: return nil
        }
    }
}

// MARK: - The rules (no state; the self-test calls these directly)

enum LedgerCore {
    static let maxCards = 100
    static let maxFiles = 150_000
    static let maxOffloadsPerCard = 40

    /// Same file: same size, and the same date give or take FAT's two seconds or a whole-hour time zone shift.
    static func sameFile(size a: Int64, mtime ma: Int64, size b: Int64, mtime mb: Int64) -> Bool {
        guard a == b else { return false }
        let d = abs(ma - mb)
        if d <= 2 { return true }
        let rem = d % 3600
        return d <= 14 * 3600 + 2 && (rem <= 2 || rem >= 3598)
    }

    static func sameFile(_ r: LedgerFile, _ f: CardFact) -> Bool {
        sameFile(size: r.size, mtime: r.mtime, size: f.size, mtime: f.mtime)
    }

    // MARK: drives

    /// The card drive a path is on, or nil when it's not a removable/external, local drive.
    static func cardVolume(containing path: String) -> URL? {
        guard let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeURLKey]), let vol = rv.volume,
              CardDetect.isCardVolume(vol) else { return nil }
        return vol
    }

    static func volumeInfo(_ vol: URL) -> LedgerVolume {
        let root = vol.standardizedFileURL.path
        let rv = try? vol.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey, .volumeTotalCapacityKey])
        let type = CardDetect.detect(root: root)
        return LedgerVolume(root: root, uuid: rv?.volumeUUIDString, name: rv?.volumeName ?? vol.lastPathComponent,
                            typeLabel: type?.label, noun: type?.noun, capacity: Int64(rv?.volumeTotalCapacity ?? 0))
    }

    static func destination(path: String, volumeName: String) -> LedgerDestination {
        let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])
        let name = volumeName.isEmpty ? (rv?.volumeName ?? "") : volumeName
        return LedgerDestination(path: path, volumeName: name, volumeUUID: rv?.volumeUUIDString)
    }

    /// Is the drive holding this destination plugged in (and the same drive, not another with its name)?
    static func isMounted(_ d: LedgerDestination) -> Bool {
        let parts = (d.path as NSString).pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return true }     // the startup disk is always here
        let root = "/Volumes/" + parts[2]
        guard OffloadAutomation.isFolder(root) else { return false }
        if let want = d.volumeUUID {
            let have = (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString
            if have != want { return false }
        }
        return true
    }

    // MARK: listing a card

    /// Every file on the card (no clutter, no hidden system folders). nil when it's too big or slow to list.
    static func list(root: String, limit: Int = 200_000, seconds: TimeInterval = 30) -> [CardFact]? {
        let deadline = Date().addingTimeInterval(seconds)
        let found = Shared(0)
        let gaveUp = Shared(false)
        var o = TransferOptions()
        o.includeHidden = false
        o.skipClutter = true
        let plan = TransferPlanner.contents(of: root, options: o, keepGoing: {
            if found.value > limit || Date() > deadline { gaveUp.value = true; return false }
            return true
        }, found: { n in found.value = n })
        if gaveUp.value { return nil }
        return plan.entries.filter { $0.kind == .file }.map {
            CardFact(rel: $0.rel, size: $0.size, mtime: Int64($0.modified.timeIntervalSince1970))
        }
    }

    // MARK: recording a job

    /// The cards a finished job read from, and which of their files it verified on every destination.
    /// `volumeOf` finds the card drive for a source path (nil for anything that isn't a card).
    static func records(job: LedgerJob, volumeOf: (String) -> LedgerVolume?) -> [LedgerRecord] {
        guard !job.destinations.isEmpty, job.manifests.count == job.destinations.count else { return [] }
        let prefix = NamePrefix.clean(job.options.namePrefix)

        // Paths (as written) that are good on every destination. With verify off nothing counts.
        var good: [String: (count: Int, size: Int64, hash: String)] = [:]
        if job.options.verify != .off {
            for rows in job.manifests {
                var seen = Set<String>()
                for r in rows where seen.insert(r.rel).inserted {
                    let old = good[r.rel]
                    if let old, old.size != r.size || old.hash != r.hash { continue }
                    good[r.rel] = ((old?.count ?? 0) + 1, r.size, r.hash)
                }
            }
        }
        let everywhere = job.destinations.count

        var volumes: [String: LedgerVolume?] = [:]          // by parent folder
        var byRoot: [String: LedgerRecord] = [:]
        for e in job.files where e.kind == .file {
            let dir = (e.source as NSString).deletingLastPathComponent
            let looked: LedgerVolume?
            if let known = volumes[dir] { looked = known } else { looked = volumeOf(e.source); volumes[dir] = .some(looked) }
            guard let vol = looked, e.source.hasPrefix(vol.root + "/") else { continue }
            let cardRel = String(e.source.dropFirst(vol.root.count + 1))
            if byRoot[vol.root] == nil {
                byRoot[vol.root] = LedgerRecord(volume: vol, offload: LedgerOffload(
                    number: 0, date: job.date, destinations: job.destinations, hash: job.options.hash,
                    verify: job.options.verify, namePrefix: prefix, verifiedFiles: 0, verifiedBytes: 0,
                    otherFiles: 0, stopped: job.stopped), files: [:])
            }
            let written = NamePrefix.apply(prefix, to: e.rel)
            if let g = good[written], g.count == everywhere, g.size == e.size {
                byRoot[vol.root]?.files[cardRel] = LedgerFile(size: e.size, mtime: Int64(e.modified.timeIntervalSince1970),
                                                              copies: [LedgerCopy(n: 0, rel: e.rel, hash: g.hash)])
                byRoot[vol.root]?.offload.verifiedFiles += 1
                byRoot[vol.root]?.offload.verifiedBytes += e.size
            } else {
                byRoot[vol.root]?.offload.otherFiles += 1
            }
        }
        return byRoot.keys.sorted().compactMap { byRoot[$0] }
    }

    /// Adds a job's record to the ledger: the same card (by its ID, or by name when it has none) gains an
    /// offload, and its files gain copies. A file with the same name but a different size or date replaces the old one.
    static func merge(_ rec: LedgerRecord, into cards: inout [LedgerCard]) {
        let v = rec.volume
        let i: Int
        if let found = cards.firstIndex(where: { c in
            if let u = v.uuid { return c.volumeUUID == u }
            return c.volumeUUID == nil && c.name == v.name
        }) {
            i = found
        } else {
            cards.append(LedgerCard(volumeUUID: v.uuid, name: v.name, typeLabel: v.typeLabel, capacity: v.capacity,
                                    lastOffload: rec.offload.date, offloads: [], files: [:]))
            i = cards.count - 1
        }
        let n = (cards[i].offloads.map(\.number).max() ?? 0) + 1
        var offload = rec.offload
        offload.number = n
        cards[i].offloads.append(offload)
        cards[i].name = v.name
        if let t = v.typeLabel { cards[i].typeLabel = t }
        if v.capacity > 0 { cards[i].capacity = v.capacity }
        cards[i].lastOffload = max(cards[i].lastOffload, offload.date)
        for (rel, f) in rec.files {
            let copies = f.copies.map { c -> LedgerCopy in var c = c; c.n = n; return c }
            if var old = cards[i].files[rel], sameFile(size: old.size, mtime: old.mtime, size: f.size, mtime: f.mtime) {
                old.copies.removeAll { c in copies.contains { $0.rel == c.rel && $0.n == c.n } }
                old.copies += copies
                cards[i].files[rel] = old
            } else {
                cards[i].files[rel] = LedgerFile(size: f.size, mtime: f.mtime, copies: copies)
            }
        }
        trim(&cards)
    }

    /// Keeps the ledger a sensible size: the newest cards, a limit on offloads per card and on files overall.
    static func trim(_ cards: inout [LedgerCard]) {
        for i in cards.indices where cards[i].offloads.count > maxOffloadsPerCard {
            let extra = cards[i].offloads.count - maxOffloadsPerCard
            let gone = Set(cards[i].offloads.prefix(extra).map(\.number))
            cards[i].offloads.removeFirst(extra)
            for (rel, f) in cards[i].files {
                var f = f
                f.copies.removeAll { gone.contains($0.n) }
                cards[i].files[rel] = f.copies.isEmpty ? nil : f
            }
        }
        cards.sort { $0.lastOffload > $1.lastOffload }
        if cards.count > maxCards { cards.removeLast(cards.count - maxCards) }
        var total = cards.reduce(0) { $0 + $1.files.count }
        while total > maxFiles, cards.count > 1, let last = cards.last {
            total -= last.files.count
            cards.removeLast()
        }
    }

    static func encode(_ cards: [LedgerCard]) -> Data? {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        return try? enc.encode(cards)
    }

    static func decode(_ data: Data) -> [LedgerCard] {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([LedgerCard].self, from: data)) ?? []
    }

    // MARK: checking a card

    /// The ledger card this drive is: same ID, or (when the ID is new or missing) same name and at least
    /// 90% of its files the same by path, size and date.
    static func match(_ v: LedgerVolume, facts: [CardFact], cards: [LedgerCard]) -> (index: Int, byName: Bool)? {
        if let u = v.uuid, let i = cards.firstIndex(where: { $0.volumeUUID == u }) { return (i, false) }
        if v.uuid == nil, let i = cards.firstIndex(where: { $0.volumeUUID == nil && $0.name == v.name }) { return (i, false) }
        guard !facts.isEmpty else { return nil }
        var best: (index: Int, hits: Int)?
        for (i, c) in cards.enumerated() where c.name == v.name && !c.files.isEmpty {
            let hits = facts.reduce(0) { n, f in (c.files[f.rel].map { sameFile($0, f) } ?? false) ? n + 1 : n }
            if Double(hits) >= 0.9 * Double(facts.count), hits > (best?.hits ?? 0) { best = (i, hits) }
        }
        return best.map { ($0.index, true) }
    }

    /// Compares what's on the card with the ledger, and (with `recheck`) confirms the copies still exist
    /// on every destination drive that's plugged in. Blocking; call off the main thread.
    static func assess(volume v: LedgerVolume, facts: [CardFact], cards: [LedgerCard], recheck: Bool = true,
                       budget: TimeInterval = 15, maxStats: Int = 60_000) -> CardCheck {
        var check = CardCheck(volumePath: v.root, volumeName: v.name, noun: v.noun)
        check.fileCount = facts.count
        guard !facts.isEmpty else { check.status = .empty; return check }
        guard let found = match(v, facts: facts, cards: cards) else {
            check.newFiles = facts
            check.newBytes = facts.reduce(0) { $0 + $1.size }
            check.status = .never
            return check
        }
        let card = cards[found.index]
        check.cardID = card.id
        check.matchedByName = found.byName
        check.lastDate = card.offloads.map(\.date).max()

        var known: [(CardFact, LedgerFile)] = []
        for f in facts {
            if let r = card.files[f.rel] {
                if sameFile(r, f) { known.append((f, r)) } else {
                    check.changedCount += 1
                    if check.changed.count < 20 { check.changed.append(f.rel) }
                }
            } else {
                check.newFiles.append(f)
                check.newBytes += f.size
            }
        }

        var offloads: [Int: LedgerOffload] = [:]
        for o in card.offloads { offloads[o.number] = o }
        var mounted: [String: Bool] = [:]               // by destination path
        var names: [String: String] = [:]               // drive key → name
        var unplugged = Set<String>()
        let deadline = Date().addingTimeInterval(budget)
        var stats = 0
        var fewest = Int.max

        for (f, r) in known {
            var present = Set<String>()
            var gone: [String: String] = [:]            // drive key → name
            for c in r.copies {
                guard let o = offloads[c.n], o.verify != .off else { continue }
                let written = NamePrefix.apply(o.namePrefix, to: c.rel)
                for d in o.destinations {
                    let key = d.driveKey
                    names[key] = d.displayName
                    if present.contains(key) { continue }
                    let here: Bool
                    if let m = mounted[d.path] { here = m } else { here = isMounted(d); mounted[d.path] = here }
                    if !recheck { present.insert(key); continue }
                    if !here {
                        unplugged.insert(d.displayName)
                        present.insert(key)
                        continue
                    }
                    if stats >= maxStats || Date() > deadline {
                        check.notRechecked += 1
                        present.insert(key)
                        continue
                    }
                    stats += 1
                    var st = stat()
                    let path = TransferEngine.join(d.path, written)
                    if lstat(path, &st) == 0 && Int64(st.st_size) == f.size {
                        present.insert(key)
                        gone[key] = nil
                    } else {
                        gone[key] = d.displayName
                    }
                }
            }
            for (key, name) in gone where !present.contains(key) { check.missing[name, default: 0] += 1 }
            fewest = min(fewest, present.count)
        }
        check.drives = known.isEmpty ? 0 : (fewest == Int.max ? 0 : fewest)
        check.unplugged = unplugged.sorted()
        check.driveNames = Array(Set(names.values)).sorted()

        if check.changedCount > 0 {
            check.status = .changed
        } else if !check.missing.isEmpty || (!known.isEmpty && check.drives == 0) {
            check.status = .missingCopies
        } else if check.newCount > 0 {
            check.status = known.isEmpty && card.files.isEmpty ? .never : .partly
        } else {
            check.status = .safe
        }
        return check
    }

    // MARK: offloading what's new

    /// An exact list of the card's new files, laid out the way the last offload laid out the card, and that
    /// offload's destinations and settings. nil when there's no earlier offload to follow.
    static func newFilesPlan(_ check: CardCheck, card: LedgerCard) -> (plan: TransferPlan, offload: LedgerOffload)? {
        guard !check.newFiles.isEmpty,
              let last = card.offloads.last(where: { !$0.destinations.isEmpty }) else { return nil }
        // How the last offload named a card path: "A007/PRIVATE/…" (the card as a folder), "PRIVATE/…"
        // (its contents), or deeper ("100CANON/…" from DCIM/100CANON).
        var base = check.volumeName + "/"
        var strip = ""
        let sample = card.files.first { kv in kv.value.copies.contains { $0.n == last.number } }
        if let sample, let copy = sample.value.copies.first(where: { $0.n == last.number }) {
            let cardRel = sample.key
            if copy.rel.hasSuffix(cardRel) {
                base = String(copy.rel.dropLast(cardRel.count))
            } else if cardRel.hasSuffix(copy.rel) {
                base = ""
                strip = String(cardRel.dropLast(copy.rel.count))
            }
        }
        var plan = TransferPlan()
        for f in check.newFiles {
            var rel = f.rel
            if !strip.isEmpty && rel.hasPrefix(strip) { rel = String(rel.dropFirst(strip.count)) }
            rel = base + rel
            plan.entries.append(PlanEntry(source: TransferEngine.join(check.volumePath, f.rel), rel: rel, kind: .file,
                                          size: f.size, modified: Date(timeIntervalSince1970: TimeInterval(f.mtime))))
            plan.fileCount += 1
            plan.totalBytes += f.size
        }
        plan.entries.sort { $0.rel < $1.rel }
        return (plan, last)
    }

    /// The copy settings for offloading new files: the last offload's checksum and name prefix, always verified.
    static func newFilesOptions(_ last: LedgerOffload) -> TransferOptions {
        var o = TransferOptions(hash: last.hash, verify: last.verify == .off ? .destination : last.verify, conflict: .skip,
                                includeHidden: true, skipClutter: true, writeLists: true)
        o.namePrefix = last.namePrefix
        return o
    }
}

// MARK: - The ledger in the app

@MainActor
final class CardLedger: ObservableObject {
    static let shared = CardLedger()

    @Published private(set) var cards: [LedgerCard] = []
    @Published private(set) var checks: [String: CardCheck] = [:]     // cards plugged in now, by volume path
    @Published private(set) var problems: [String: String] = [:]       // why "Offload New Files" couldn't start
    @Published private(set) var dismissed = Set<String>()

    private weak var transfer: TransferModel?
    private var checking = Set<String>()
    private var again = Set<String>()
    private let saveQueue = DispatchQueue(label: "stowmap.cardledger.save", qos: .utility)

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Stowmap/CardLedger.json")
    }

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL) { cards = LedgerCore.decode(data) }
    }

    private func save() {
        let snapshot = cards
        let url = Self.fileURL
        saveQueue.async {
            guard let data = LedgerCore.encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func card(_ id: UUID?) -> LedgerCard? { id.flatMap { id in cards.first { $0.id == id } } }

    /// Banners to show on Copy & Verify, by name.
    var visibleChecks: [CardCheck] {
        checks.values.filter { $0.status != .empty && !dismissed.contains($0.volumePath) }
            .sorted { $0.volumeName.localizedStandardCompare($1.volumeName) == .orderedAscending }
    }

    // MARK: drives coming and going

    /// Connects to the queue and checks the cards already plugged in (quietly).
    func attach(_ t: TransferModel) {
        transfer = t
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        for u in urls { check(u, notify: false) }
    }

    func volumeMounted(_ url: URL) {
        let path = url.standardizedFileURL.path
        dismissed.remove(path)
        problems[path] = nil
        check(url, notify: true)
    }

    func volumeUnmounted(_ url: URL) {
        let path = url.standardizedFileURL.path
        checks[path] = nil
        problems[path] = nil
        dismissed.remove(path)
    }

    /// Lists the card off the main thread and compares it with the ledger.
    func check(_ url: URL, notify: Bool) {
        let path = url.standardizedFileURL.path
        if checking.contains(path) { again.insert(path); return }
        checking.insert(path)
        let cards = self.cards
        Task.detached(priority: .utility) { [weak self] in
            let result = Self.inspect(url, cards: cards)
            await self?.finishCheck(path: path, url: url, result: result, notify: notify)
        }
    }

    /// nil when the drive isn't one to check: not a card drive, a destination, or a big drive that was only
    /// partly copied from once (a project drive, not a card).
    nonisolated private static func inspect(_ url: URL, cards: [LedgerCard]) -> CardCheck? {
        guard CardDetect.isCardVolume(url) else { return nil }
        let vol = LedgerCore.volumeInfo(url)
        if let u = vol.uuid,
           cards.contains(where: { c in c.offloads.contains { o in o.destinations.contains { $0.volumeUUID == u } } }),
           !cards.contains(where: { $0.volumeUUID == u }) {
            return nil
        }
        let byID = vol.uuid.flatMap { u in cards.first { $0.volumeUUID == u } }
        let byName = cards.first { $0.name == vol.name }
        if vol.typeLabel == nil {
            // Not a camera card: only drives that were offloaded more or less whole (media recorders, SSDs).
            guard let c = byID ?? byName else { return nil }
            let used = OffloadAutomation.usedBytes(vol.root)
            guard used == 0 || c.verifiedBytes * 2 >= used else { return nil }
        }
        guard let facts = LedgerCore.list(root: vol.root) else { return nil }
        return LedgerCore.assess(volume: vol, facts: facts, cards: cards)
    }

    private func finishCheck(path: String, url: URL, result: CardCheck?, notify: Bool) {
        checking.remove(path)
        guard FileManager.default.fileExists(atPath: path) else { checks[path] = nil; return }
        checks[path] = result
        if let r = result, r.matchedByName, let id = r.cardID, let uuid = (try? url.resourceValues(forKeys: [.volumeUUIDStringKey]))?.volumeUUIDString,
           let i = cards.firstIndex(where: { $0.id == id }) {
            // Recognised by its files: adopt the new ID so later offloads add to the same card.
            cards[i].volumeUUID = uuid
            save()
        }
        if again.remove(path) != nil { check(url, notify: false) }     // the ledger changed while it was looking
        guard notify, let r = result, let text = r.notification else { return }
        // Let an offload preset speak first; if it started or offered an offload, it already said so.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard self.checks[path] != nil, !OffloadAutomation.shared.hasActivity(volume: path) else { return }
            OffloadNotifier.post(text)
        }
    }

    // MARK: recording

    /// Called when any copy job ends. Works out off the main thread which cards it read from.
    func recordFinished(engine: TransferEngine, dests: [TransferModel.DestItem], options: TransferOptions, stopped: Bool) {
        let files = engine.plan.entries.filter { $0.kind == .file }
        guard !files.isEmpty, !dests.isEmpty else { return }
        let manifests = engine.manifestRows
        let date = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let destinations = dests.map { LedgerCore.destination(path: $0.path, volumeName: $0.volumeName) }
            let job = LedgerJob(files: files, manifests: manifests, destinations: destinations, options: options,
                                stopped: stopped, date: date)
            let records = LedgerCore.records(job: job) { path in
                LedgerCore.cardVolume(containing: path).map(LedgerCore.volumeInfo)
            }
            guard !records.isEmpty else { return }
            Task { @MainActor in self?.add(records) }
        }
    }

    private func add(_ records: [LedgerRecord]) {
        for r in records { LedgerCore.merge(r, into: &cards) }
        save()
        for r in records where FileManager.default.fileExists(atPath: r.volume.root) {
            problems[r.volume.root] = nil
            check(URL(fileURLWithPath: r.volume.root), notify: false)
        }
    }

    // MARK: actions

    func dismiss(_ path: String) { dismissed.insert(path) }

    func forget(_ id: UUID) {
        cards.removeAll { $0.id == id }
        save()
        for (path, c) in checks where c.cardID == id { check(URL(fileURLWithPath: path), notify: false) }
    }

    /// Lines up a copy of only the card's new files, to the drives the last offload used.
    func offloadNew(_ check: CardCheck) {
        guard let transfer else { problems[check.volumePath] = "The copy queue isn't ready yet."; return }
        guard let saved = self.card(check.cardID), let made = LedgerCore.newFilesPlan(check, card: saved) else {
            offloadWhole(check)
            return
        }
        let plan = made.plan, last = made.offload
        let here = last.destinations.filter { OffloadAutomation.isFolder($0.path) }
        guard !here.isEmpty else {
            let names = OffloadAutomation.list(last.destinations.map(\.displayName))
            problems[check.volumePath] = "\(names) \(last.destinations.count == 1 ? "isn't" : "aren't") plugged in. Plug \(last.destinations.count == 1 ? "it" : "one") in, or add the card on the form."
            return
        }
        let n = plan.fileCount
        let title = "Offload \(Fmt.count(n)) new file\(n == 1 ? "" : "s") from \(check.volumeName)"
        transfer.enqueueExact(plan: plan, source: check.volumePath, dests: here.map(\.path),
                              options: LedgerCore.newFilesOptions(last), title: title)
        problems[check.volumePath] = nil
        dismissed.insert(check.volumePath)
    }

    /// Never offloaded: puts the card on the copy form.
    func offloadWhole(_ check: CardCheck) {
        guard let transfer else { return }
        transfer.inspectID = nil
        transfer.mode = 0
        transfer.addSources([URL(fileURLWithPath: check.volumePath)])
        dismissed.insert(check.volumePath)
    }
}
