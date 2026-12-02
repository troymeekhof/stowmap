import Foundation

// Offload presets: what to do when a known card is plugged in. A preset holds its own copy settings
// (TransferOptions), so report, name prefix and proxy settings travel with it.

/// Which cards a preset is for.
struct CardMatch: Codable, Sendable {
    enum NameRule: String, Codable, CaseIterable, Identifiable, Sendable {
        case contains, startsWith
        var id: String { rawValue }
        var title: String { self == .contains ? "contains" : "starts with" }
    }

    var cardType: CardType?           // nil = any camera card
    var nameRule: NameRule = .contains
    var name = ""                     // empty = any name

    init(cardType: CardType? = nil, nameRule: NameRule = .contains, name: String = "") {
        self.cardType = cardType
        self.nameRule = nameRule
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardType = try c.decodeIfPresent(CardType.self, forKey: .cardType)
        nameRule = (try? c.decodeIfPresent(NameRule.self, forKey: .nameRule)) ?? .contains
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
    }

    var pattern: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// A drive matches when its card type (if one is set) and its name (if a pattern is set) both fit.
    /// With no name pattern, only a recognised camera card matches, so plugging in an ordinary drive
    /// never starts anything.
    func matches(volumeName: String, card: CardType?) -> Bool {
        if let cardType, card != cardType { return false }
        let p = pattern
        if p.isEmpty { return card != nil }
        switch nameRule {
        case .contains: return volumeName.range(of: p, options: [.caseInsensitive, .diacriticInsensitive]) != nil
        case .startsWith: return volumeName.range(of: p, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil
        }
    }

    /// "Any camera card", "Sony cards (XAVC) named A0…"
    var summary: String {
        var s = cardType.map { $0.label } ?? "Any camera card"
        let p = pattern
        if !p.isEmpty {
            s = cardType == nil ? "Any drive" : s
            s += " with a name that \(nameRule.title) “\(p)”"
        }
        return s
    }
}

struct OffloadPreset: Codable, Identifiable, Sendable {
    var id = UUID()
    var name = "New preset"
    var match = CardMatch()
    var destinations: [String] = []    // 1–3 absolute folder paths (the app isn't sandboxed; plain paths)
    var subfolder = "{date}_{n}"       // made inside each destination; empty copies the card as its own folder
    var reelPrefix = "A"
    var nextReel = 1
    var options = TransferOptions()
    var autoStart = false
    var ejectWhenVerified = true

    static let maxDestinations = 3

    init(name: String = "New preset") { self.name = name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? UUID()
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? "Preset"
        match = (try? c.decodeIfPresent(CardMatch.self, forKey: .match)) ?? CardMatch()
        destinations = (try? c.decodeIfPresent([String].self, forKey: .destinations)) ?? []
        subfolder = (try? c.decodeIfPresent(String.self, forKey: .subfolder)) ?? ""
        reelPrefix = (try? c.decodeIfPresent(String.self, forKey: .reelPrefix)) ?? "A"
        nextReel = max(1, (try? c.decodeIfPresent(Int.self, forKey: .nextReel)) ?? 1)
        options = (try? c.decodeIfPresent(TransferOptions.self, forKey: .options)) ?? TransferOptions()
        autoStart = (try? c.decodeIfPresent(Bool.self, forKey: .autoStart)) ?? false
        ejectWhenVerified = (try? c.decodeIfPresent(Bool.self, forKey: .ejectWhenVerified)) ?? autoStart
    }

    /// "A007" for reel 7.
    func reel(_ n: Int? = nil) -> String { OffloadTemplate.reel(prefix: reelPrefix, number: n ?? nextReel) }

    var usesReel: Bool { subfolder.contains("{n}") }

    /// The subfolder for the next card, e.g. "2026-12-02_A007".
    func folder(card: String, date: Date = Date()) -> String {
        OffloadTemplate.expand(subfolder, date: date, card: card, preset: name, reel: reel())
    }
}

/// Subfolder templates: {date} (yyyy-MM-dd), {card} (volume name), {preset}, {n} (reel, e.g. A007).
enum OffloadTemplate {
    static let tokens = ["{date}", "{card}", "{preset}", "{n}"]

    static func reel(prefix: String, number: Int) -> String {
        let p = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        return p + String(format: "%03d", max(0, number))
    }

    static func day(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    /// A value going into a folder name: no slashes or colons, no leading dots.
    private static func clean(_ s: String) -> String {
        var out = s.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        while out.hasPrefix(".") { out.removeFirst() }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The template with its tokens filled in. "/" in the template makes nested folders; empty,
    /// "." and ".." parts are dropped so the result always stays inside the destination.
    static func expand(_ template: String, date: Date, card: String, preset: String, reel: String) -> String {
        var s = template
        s = s.replacingOccurrences(of: "{date}", with: clean(day(date)))
        s = s.replacingOccurrences(of: "{card}", with: clean(card))
        s = s.replacingOccurrences(of: "{preset}", with: clean(preset))
        s = s.replacingOccurrences(of: "{n}", with: clean(reel))
        let parts = s.split(separator: "/").map { clean(String($0).replacingOccurrences(of: ":", with: "-")) }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return parts.joined(separator: "/")
    }
}

/// The saved presets, in ~/Library/Application Support/Stowmap/Presets.json.
@MainActor
final class PresetStore: ObservableObject {
    static let shared = PresetStore()

    @Published private(set) var presets: [OffloadPreset] = []

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Stowmap/Presets.json")
    }

    private init() {
        presets = Self.load(from: Self.fileURL)
    }

    nonisolated static func load(from url: URL) -> [OffloadPreset] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return decode(data)
    }

    nonisolated static func decode(_ data: Data) -> [OffloadPreset] {
        (try? JSONDecoder().decode([OffloadPreset].self, from: data)) ?? []
    }

    nonisolated static func encode(_ presets: [OffloadPreset]) -> Data? {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? enc.encode(presets)
    }

    private func save() {
        guard let data = Self.encode(presets) else { return }
        let url = Self.fileURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func preset(_ id: UUID) -> OffloadPreset? { presets.first { $0.id == id } }

    /// Adds a new preset or replaces the one with the same id.
    func upsert(_ p: OffloadPreset) {
        var p = p
        p.destinations = Array(p.destinations.prefix(OffloadPreset.maxDestinations))
        p.nextReel = max(1, p.nextReel)
        if let i = presets.firstIndex(where: { $0.id == p.id }) { presets[i] = p } else { presets.append(p) }
        save()
    }

    func delete(_ id: UUID) {
        presets.removeAll { $0.id == id }
        save()
    }

    /// Moves the reel counter on after a card was lined up.
    func bumpReel(_ id: UUID) {
        guard let i = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[i].nextReel += 1
        save()
    }

    /// Presets that fit this drive, in list order.
    func matching(volumeName: String, card: CardType?) -> [OffloadPreset] {
        presets.filter { $0.match.matches(volumeName: volumeName, card: card) }
    }
}
