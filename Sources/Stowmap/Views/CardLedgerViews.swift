import SwiftUI
import AppKit

// Card memory on screen: a banner per plugged-in card on Copy & Verify, a word on its sidebar row,
// and a sheet with the card's offload history.

private extension CardCheck.Status {
    var tint: Color {
        switch self {
        case .safe: return Theme.good
        case .partly: return Theme.amber
        case .never: return Theme.cyan
        case .changed: return Theme.warn
        case .missingCopies: return Theme.bad
        case .empty: return Theme.textSecondary
        }
    }
    var symbol: String {
        switch self {
        case .safe: return "checkmark.seal.fill"
        case .partly: return "plus.circle.fill"
        case .never: return "sdcard.fill"
        case .changed, .missingCopies: return "exclamationmark.triangle.fill"
        case .empty: return "sdcard"
        }
    }
}

private struct CardSheetItem: Identifiable {
    let id: UUID                       // LedgerCard.id
    let volumePath: String
}

/// "A007 was offloaded and verified on 2 drives on Nov 28. Safe to format."  [Show Details] [Dismiss]
struct CardLedgerBanner: View {
    @ObservedObject private var ledger = CardLedger.shared
    @State private var sheet: CardSheetItem?

    var body: some View {
        let shown = ledger.visibleChecks
        if !shown.isEmpty {
            VStack(spacing: 8) {
                ForEach(shown) { c in row(c) }
            }
            .sheet(item: $sheet) { item in
                CardDetailsSheet(cardID: item.id, volumePath: item.volumePath)
            }
        }
    }

    private func row(_ c: CardCheck) -> some View {
        let tint = c.status.tint
        let problem = ledger.problems[c.volumePath]
        return HStack(spacing: 12) {
            Image(systemName: c.status.symbol).font(.system(size: 15)).foregroundStyle(tint).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.headline).font(.system(size: 12.5, weight: .semibold)).lineLimit(2)
                ForEach(c.notes, id: \.self) { note in
                    Text(note).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                }
                if let problem {
                    Text(problem).font(.system(size: 11.5)).foregroundStyle(Theme.warn).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button("Dismiss") { ledger.dismiss(c.volumePath) }
                .buttonStyle(QuietButtonStyle())
            if c.cardID != nil {
                Button("Show Details") { sheet = c.cardID.map { CardSheetItem(id: $0, volumePath: c.volumePath) } }
                    .buttonStyle(QuietButtonStyle())
            }
            if c.status == .never {
                Button { ledger.offloadWhole(c) } label: { Label("Offload…", systemImage: "arrow.down.circle.fill") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .help("Put this card on the copy form")
            } else if c.newCount > 0 {
                Button { ledger.offloadNew(c) } label: { Label("Offload New Files", systemImage: "arrow.down.circle.fill") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .help("Copy only the \(Fmt.count(c.newCount)) new files (\(Fmt.bytes(c.newBytes))) to the drives the last offload used")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(tint.opacity(0.08))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(tint.opacity(0.22), lineWidth: 1))
        )
    }
}

/// The small word on a card's sidebar row: "Offloaded", "214 new".
struct CardLedgerBadge: View {
    @ObservedObject private var ledger = CardLedger.shared
    var path: String

    var body: some View {
        if let c = ledger.checks[path], c.status != .empty {
            HStack(spacing: 3) {
                Image(systemName: c.status.symbol).font(.system(size: 8.5, weight: .bold))
                Text(c.badge).font(.system(size: 9.5, weight: .semibold)).lineLimit(1)
            }
            .foregroundStyle(c.status.tint)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(c.status.tint.opacity(0.12)))
            .fixedSize()
            .help(c.headline)
        }
    }
}

/// Every offload of one card, newest first, and Forget This Card.
struct CardDetailsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var ledger = CardLedger.shared
    let cardID: UUID
    let volumePath: String
    @State private var confirmForget = false

    private static let when: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let card = ledger.card(cardID) {
                header(card)
                if let c = ledger.checks[volumePath] {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(c.headline).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(c.status.tint)
                        ForEach(c.notes, id: \.self) { Text($0).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary) }
                        if c.changedCount > 0 {
                            Text("Changed: " + c.changed.prefix(5).map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
                                 + (c.changedCount > 5 ? " and \(Fmt.count(c.changedCount - 5)) more" : ""))
                                .font(.system(size: 11.5)).foregroundStyle(Theme.warn).lineLimit(3)
                        }
                    }
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(Array(card.offloads.reversed())) { o in offloadRow(o) }
                    }
                }
                .frame(maxHeight: 320)
            } else {
                Text("Stowmap doesn't remember this card any more.")
                    .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            }
            HStack {
                if ledger.card(cardID) != nil {
                    Button("Forget This Card") { confirmForget = true }
                        .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                        .help("Stowmap stops remembering what was offloaded from this card. Your copies aren't touched.")
                }
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 560)
        .background(Theme.windowBackground)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .confirmationDialog("Forget this card?", isPresented: $confirmForget) {
            Button("Forget This Card", role: .destructive) {
                ledger.forget(cardID)
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Stowmap will treat it as a card it has never offloaded. Your copies stay where they are.")
        }
    }

    private func header(_ card: LedgerCard) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sdcard.fill").font(.system(size: 20)).foregroundStyle(Theme.brand)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name).font(.system(size: 18, weight: .bold, design: .rounded))
                let parts = [card.typeLabel, card.capacity > 0 ? Fmt.bytes(card.capacity) : nil,
                             "\(Fmt.count(card.files.count)) files remembered"].compactMap { $0 }
                Text(parts.joined(separator: "  ·  ")).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
        }
    }

    private func offloadRow(_ o: LedgerOffload) -> some View {
        let names = OffloadAutomation.list(o.destinations.map(\.displayName))
        var what = o.verify == .off
            ? "\(Fmt.count(o.verifiedFiles + o.otherFiles)) files copied; verify was off, so none count as safe"
            : "\(Fmt.count(o.verifiedFiles)) files verified (\(Fmt.bytes(o.verifiedBytes)))"
        if o.verify != .off && o.otherFiles > 0 { what += ", \(Fmt.count(o.otherFiles)) not verified everywhere" }
        if o.stopped { what += ", stopped early" }
        let ok = o.verify != .off && o.otherFiles == 0 && !o.stopped
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .font(.system(size: 13)).foregroundStyle(ok ? Theme.good : Theme.warn).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.when.string(from: o.date)).font(.system(size: 12.5, weight: .semibold))
                Text("To \(names)").font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                Text("\(what)  ·  \(o.hash.title)").font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.05)))
    }
}
