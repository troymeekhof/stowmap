import SwiftUI
import AppKit

// Offload presets: the header menu on Copy & Verify, the "card plugged in" banner, and the editor.

// MARK: - Header menu

/// "Presets" in the Copy & Verify header: use one on the form, save the form as one, or manage them.
struct PresetsMenu: View {
    @EnvironmentObject var transfer: TransferModel
    @ObservedObject private var store = PresetStore.shared
    @State private var sheet: PresetSheetKind?

    var body: some View {
        Menu {
            if !store.presets.isEmpty {
                Section("Use on this copy") {
                    ForEach(store.presets) { p in
                        Button(p.name) { apply(p) }
                    }
                }
                Divider()
            }
            Button("Save Current Settings as Preset…") {
                var p = OffloadPreset(name: "")
                p.options = transfer.formOptions
                p.destinations = Array(transfer.destinations.map(\.path).prefix(OffloadPreset.maxDestinations))
                sheet = .saveCurrent(p)
            }
            Button("Manage Presets…") { sheet = .manage }
        } label: {
            Label("Presets", systemImage: "sdcard")
                .font(.system(size: 12, weight: .semibold))
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help("Offload presets: settings and destinations for a kind of card")
        .sheet(item: $sheet) { kind in
            switch kind {
            case .manage: PresetSheet(start: nil)
            case .saveCurrent(let p): PresetSheet(start: p)
            }
        }
    }

    /// Puts the preset's settings and destinations into the form. (Its subfolder and reel number
    /// are used when it offloads a card.)
    private func apply(_ p: OffloadPreset) {
        transfer.mode = 0
        transfer.inspectID = nil
        transfer.applyFormOptions(p.options)
        for d in transfer.destinations { transfer.removeDestination(d.path) }
        for d in p.destinations.prefix(OffloadPreset.maxDestinations) {
            transfer.addDestination(URL(fileURLWithPath: d, isDirectory: true))
        }
    }
}

enum PresetSheetKind: Identifiable {
    case manage
    case saveCurrent(OffloadPreset)
    var id: String {
        switch self {
        case .manage: return "manage"
        case .saveCurrent(let p): return "save-" + p.id.uuidString
        }
    }
}

// MARK: - Card banner

/// "Sony card A007 plugged in. Offload with ‘Shoot day’?" [Offload] [Not now]
struct OffloadBanner: View {
    @ObservedObject private var automation = OffloadAutomation.shared
    @ObservedObject private var store = PresetStore.shared

    var body: some View {
        if !automation.prompts.isEmpty {
            VStack(spacing: 8) {
                ForEach(automation.prompts) { prompt in row(prompt) }
            }
        }
    }

    private func row(_ prompt: OffloadPrompt) -> some View {
        let preset = prompt.presetID.flatMap { store.preset($0) }
        let tint = prompt.problem == nil ? Theme.cyan : Theme.warn
        return HStack(spacing: 12) {
            Image(systemName: "sdcard.fill").font(.system(size: 15)).foregroundStyle(tint).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(prompt.cardText) plugged in. Offload with ‘\(preset?.name ?? "a preset")’?")
                    .font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                if let problem = prompt.problem {
                    Text(problem).font(.system(size: 11.5)).foregroundStyle(Theme.warn).lineLimit(2)
                } else if let preset {
                    Text(detail(preset)).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if prompt.presetIDs.count > 1 {
                Menu {
                    ForEach(Array(prompt.presetIDs.dropFirst()), id: \.self) { id in
                        if let p = store.preset(id) {
                            Button(p.name) { automation.accept(prompt, presetID: id) }
                        }
                    }
                } label: {
                    Text("Another preset").font(.system(size: 12, weight: .semibold))
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            Button("Not now") { automation.dismiss(prompt) }
                .buttonStyle(QuietButtonStyle())
            Button { automation.accept(prompt) } label: {
                Label(prompt.problem == nil ? "Offload" : "Try Again", systemImage: "arrow.down.circle.fill")
            }
            .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
            .disabled(preset == nil)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 1))
        )
    }

    private func detail(_ p: OffloadPreset) -> String {
        let n = p.destinations.count
        let names = OffloadAutomation.list(p.destinations.map(OffloadAutomation.driveName))
        var s = "To \(n == 0 ? "no destination yet" : names)"
        if p.usesReel { s += " as \(p.reel())" }
        if p.ejectWhenVerified && p.options.verify != .off { s += ", ejected once verified" }
        return s + "."
    }
}

// MARK: - Manage sheet

/// The list of presets, and the editor for one. Opens straight into the editor when saving the form.
struct PresetSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = PresetStore.shared
    @State private var editing: OffloadPreset?
    @State private var editingIsNew = false
    private let closeAfterEdit: Bool

    init(start: OffloadPreset?) {
        _editing = State(initialValue: start)
        _editingIsNew = State(initialValue: start != nil)
        closeAfterEdit = start != nil
    }

    var body: some View {
        Group {
            if let draft = editing {
                editor(draft)
            } else {
                list
            }
        }
        .frame(width: 600)
        .background(Theme.windowBackground)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
    }

    private func editor(_ draft: OffloadPreset) -> some View {
        var deleteAction: (() -> Void)?
        if !editingIsNew {
            deleteAction = {
                store.delete(draft.id)
                finishEditing()
            }
        }
        return PresetEditor(preset: draft, isNew: editingIsNew,
                            onSave: { p in
                                store.upsert(p)
                                finishEditing()
                            },
                            onDelete: deleteAction,
                            onCancel: { finishEditing() })
            .id(draft.id)
    }

    private func finishEditing() {
        if closeAfterEdit { dismiss() } else { editing = nil }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHead(title: "Offload presets",
                      subtitle: "Settings and destinations for a kind of card. When a card that fits is plugged in, Stowmap offers to offload it, or starts on its own.")
            if store.presets.isEmpty {
                Text("No presets yet. Make one for each camera or job you offload often.")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 90)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(store.presets) { p in row(p) }
                    }
                }
                .frame(maxHeight: 320)
            }
            HStack {
                Button {
                    editingIsNew = true
                    editing = OffloadPreset(name: "")
                } label: { Label("New Preset", systemImage: "plus") }
                    .buttonStyle(QuietButtonStyle())
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
    }

    private func row(_ p: OffloadPreset) -> some View {
        HStack(spacing: 10) {
            Image(systemName: p.autoStart ? "bolt.circle.fill" : "sdcard.fill")
                .font(.system(size: 14)).foregroundStyle(p.autoStart ? Theme.amber : Theme.cyan).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(p.name.isEmpty ? "Untitled" : p.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(summary(p)).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            IconButton(symbol: "pencil", help: "Edit") {
                editingIsNew = false
                editing = p
            }
            IconButton(symbol: "trash", help: "Delete", tint: Theme.bad) { store.delete(p.id) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.04)))
    }

    private func summary(_ p: OffloadPreset) -> String {
        let n = p.destinations.count
        var parts = [p.match.summary, n == 0 ? "no destination" : "\(n) drive\(n == 1 ? "" : "s")"]
        if p.usesReel { parts.append("next \(p.reel())") }
        parts.append(p.autoStart ? "starts by itself" : "asks first")
        return parts.joined(separator: "  ·  ")
    }
}

private struct SheetHead: View {
    var title: String
    var subtitle: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sdcard.fill").font(.system(size: 20)).foregroundStyle(Theme.brand)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 18, weight: .bold, design: .rounded))
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - Editor

struct PresetEditor: View {
    enum MatchMode: String, CaseIterable, Identifiable {
        case any, cardType, name
        var id: String { rawValue }
        var title: String {
            switch self {
            case .any: return "Any camera card"
            case .cardType: return "One kind of card"
            case .name: return "By name"
            }
        }
    }

    @State private var draft: OffloadPreset
    @State private var mode: MatchMode
    @State private var cardType: CardType
    let isNew: Bool
    var onSave: (OffloadPreset) -> Void
    var onDelete: (() -> Void)?
    var onCancel: () -> Void

    init(preset: OffloadPreset, isNew: Bool, onSave: @escaping (OffloadPreset) -> Void,
         onDelete: (() -> Void)?, onCancel: @escaping () -> Void) {
        _draft = State(initialValue: preset)
        let m = preset.match
        _mode = State(initialValue: !m.pattern.isEmpty ? .name : (m.cardType != nil ? .cardType : .any))
        _cardType = State(initialValue: m.cardType ?? .sonyXAVC)
        self.isNew = isNew
        self.onSave = onSave
        self.onDelete = onDelete
        self.onCancel = onCancel
    }

    private var blocker: String? {
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Give the preset a name." }
        if draft.destinations.isEmpty { return "Add at least one destination folder." }
        if mode == .name && draft.match.pattern.isEmpty { return "Type the name to look for." }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            SheetHead(title: isNew ? "New preset" : "Edit preset",
                      subtitle: "What to do with a card that fits. The card's contents go into a new folder on each drive.")
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    field("Name") {
                        TextField("Shoot day", text: $draft.name).textFieldStyle(.roundedBorder)
                    }
                    cardSection
                    destinationSection
                    folderSection
                    copySection
                    automationSection
                }
                .padding(.trailing, 6)
            }
            .frame(maxHeight: 520)
            footer
        }
        .padding(22)
    }

    // MARK: sections

    private var cardSection: some View {
        field("Cards it's for") {
            HStack(spacing: 8) {
                Picker("", selection: $mode) {
                    ForEach(MatchMode.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.menu).labelsHidden().fixedSize()
                if mode == .cardType {
                    Picker("", selection: $cardType) {
                        ForEach(CardType.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
                }
                if mode == .name {
                    Picker("", selection: $draft.match.nameRule) {
                        ForEach(CardMatch.NameRule.allCases) { Text("Name \($0.title)").tag($0) }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
                    TextField("A0", text: $draft.match.name).textFieldStyle(.roundedBorder).frame(width: 140)
                }
                Spacer(minLength: 0)
            }
            note(mode == .name ? "Any drive whose name fits, camera card or not."
                               : "Cards are recognised by the folders their camera writes, like PRIVATE/M4ROOT on Sony.")
        }
    }

    private var destinationSection: some View {
        field("Copy to (up to three drives)") {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(draft.destinations, id: \.self) { d in
                    HStack(spacing: 8) {
                        Image(systemName: "externaldrive.fill").font(.system(size: 12))
                            .foregroundStyle(OffloadAutomation.isFolder(d) ? Theme.cyan : Theme.textTertiary).frame(width: 18)
                        DriveBadge(name: OffloadAutomation.driveName(d))
                        Text(d).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                            .lineLimit(1).truncationMode(.head)
                        Spacer(minLength: 6)
                        if !OffloadAutomation.isFolder(d) {
                            Text("Not plugged in").font(.system(size: 10.5)).foregroundStyle(Theme.warn)
                        }
                        IconButton(symbol: "xmark", help: "Remove") { draft.destinations.removeAll { $0 == d } }
                    }
                }
                Button { chooseDestination() } label: { Label("Add Folder…", systemImage: "plus") }
                    .buttonStyle(QuietButtonStyle())
                    .disabled(draft.destinations.count >= OffloadPreset.maxDestinations)
                    .opacity(draft.destinations.count >= OffloadPreset.maxDestinations ? 0.4 : 1)
            }
        }
    }

    private var folderSection: some View {
        field("New folder for each card") {
            HStack(spacing: 8) {
                TextField("{date}_{n}", text: $draft.subfolder).textFieldStyle(.roundedBorder)
                Menu {
                    ForEach(OffloadTemplate.tokens, id: \.self) { t in
                        Button(tokenTitle(t)) { draft.subfolder += t }
                    }
                } label: {
                    Text("Insert").font(.system(size: 12, weight: .semibold))
                }
                .menuStyle(.borderlessButton).fixedSize()
            }
            HStack(spacing: 8) {
                Text("Reel").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                TextField("A", text: $draft.reelPrefix).textFieldStyle(.roundedBorder).frame(width: 44)
                Text("Next card").font(.system(size: 12)).foregroundStyle(Theme.textSecondary).padding(.leading, 8)
                Text(draft.reel()).font(.system(size: 12.5, weight: .semibold, design: .rounded)).monospacedDigit()
                Stepper("", value: $draft.nextReel, in: 1...999).labelsHidden()
                Spacer(minLength: 0)
            }
            note(example)
        }
    }

    private var copySection: some View {
        field("Copy settings") {
            HStack(alignment: .top, spacing: 14) {
                small("Checksum") {
                    Picker("", selection: $draft.options.hash) {
                        ForEach(HashKind.allCases) { Text($0.title).tag($0) }
                    }
                }
                small("Verify") {
                    Picker("", selection: $draft.options.verify) {
                        ForEach(VerifyMode.allCases) { Text($0.title).tag($0) }
                    }
                }
                small("If a file is already there") {
                    Picker("", selection: $draft.options.conflict) {
                        ForEach(ConflictPolicy.allCases) { Text($0.title).tag($0) }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Include hidden files", isOn: $draft.options.includeHidden)
                Toggle("Write a checksum list in each destination (MHL)", isOn: $draft.options.writeLists)
                Toggle("Write an offload report (PDF)", isOn: $draft.options.report)
                Toggle("Make proxies for Resolve once verified", isOn: $draft.options.proxies.enabled)
            }
            .toggleStyle(.checkbox).font(.system(size: 12))
            if let extra = extras { note(extra) }
        }
    }

    private var automationSection: some View {
        field("When a card that fits is plugged in") {
            VStack(alignment: .leading, spacing: 6) {
                Toggle("Start automatically", isOn: $draft.autoStart)
                Toggle("Eject the card once every file is verified", isOn: $draft.ejectWhenVerified)
                    .disabled(draft.options.verify == .off)
            }
            .toggleStyle(.checkbox).font(.system(size: 12))
            .onChange(of: draft.autoStart) { on in
                if on { draft.ejectWhenVerified = true }
            }
            note(draft.options.verify == .off
                 ? "With Verify off, cards are never ejected."
                 : (draft.autoStart ? "Starts as soon as the card mounts. If a drive is missing, you'll see why instead."
                                    : "You'll see a banner on Copy & Verify with an Offload button."))
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let onDelete {
                Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.bad))
            }
            if let b = blocker {
                Text(b).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer()
            Button("Cancel") { onCancel() }.buttonStyle(QuietButtonStyle()).keyboardShortcut(.cancelAction)
            Button { save() } label: { Label("Save Preset", systemImage: "checkmark") }
                .buttonStyle(GlowButtonStyle())
                .disabled(blocker != nil)
                .opacity(blocker != nil ? 0.45 : 1)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: helpers

    private func save() {
        guard blocker == nil else { return }
        var p = draft
        p.name = p.name.trimmingCharacters(in: .whitespacesAndNewlines)
        switch mode {
        case .any: p.match = CardMatch()
        case .cardType: p.match = CardMatch(cardType: cardType)
        case .name: p.match = CardMatch(cardType: nil, nameRule: p.match.nameRule, name: p.match.pattern)
        }
        if p.options.verify == .off { p.ejectWhenVerified = false }
        onSave(p)
    }

    private func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Use Folder"
        panel.message = "Choose a folder to offload cards into"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.standardizedFileURL.path
        guard !draft.destinations.contains(path), draft.destinations.count < OffloadPreset.maxDestinations else { return }
        draft.destinations.append(path)
    }

    private var example: String {
        let sub = OffloadTemplate.expand(draft.subfolder, date: Date(), card: "SD_CARD",
                                         preset: draft.name.isEmpty ? "Preset" : draft.name, reel: draft.reel())
        let base = draft.destinations.first.map(OffloadAutomation.driveName) ?? "Destination"
        if sub.isEmpty { return "Example: \(base) › SD_CARD (the card as its own folder)" }
        return "Example: \(base) › \(sub.replacingOccurrences(of: "/", with: " › "))"
    }

    /// Settings the preset carries from the form that aren't edited here.
    private var extras: String? {
        var parts: [String] = []
        if !draft.options.namePrefix.isEmpty { parts.append("File names start with “\(draft.options.namePrefix)”") }
        if draft.options.proxies.enabled {
            parts.append("Proxies: \(draft.options.proxies.codec.title), \(draft.options.proxies.size.title.lowercased())")
        }
        return parts.isEmpty ? nil : parts.joined(separator: ". ") + "."
    }

    private func tokenTitle(_ t: String) -> String {
        switch t {
        case "{date}": return "Date  {date}"
        case "{card}": return "Card name  {card}"
        case "{preset}": return "Preset name  {preset}"
        case "{n}": return "Reel number  {n}"
        default: return t
        }
    }

    private func field<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.textSecondary)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func small<P: View>(_ title: String, @ViewBuilder _ picker: () -> P) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10.5, weight: .medium)).foregroundStyle(Theme.textTertiary)
            picker().pickerStyle(.menu).labelsHidden()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
