import SwiftUI

/// Under the copy options: the offload report checkbox, and "More options" (collapsed) with the
/// file name prefix. Shows a quiet hint when camera-named files would land on files already there.
struct CopyExtraOptions: View {
    @EnvironmentObject var transfer: TransferModel
    @State private var showMore = false
    @State private var collision: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Add an offload report (PDF) in each destination", isOn: $transfer.report)
                .toggleStyle(.checkbox).font(.system(size: 12))
            DisclosureGroup(isExpanded: $showMore) {
                HStack(spacing: 10) {
                    Text("Add to the front of every file name").font(.system(size: 12))
                    TextField("A001_", text: $transfer.namePrefix)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12))
                        .frame(width: 140)
                    if !NamePrefix.clean(transfer.namePrefix).isEmpty {
                        Text("C0001.MP4 becomes \(NamePrefix.clean(transfer.namePrefix))C0001.MP4. Folder names stay the same.")
                            .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 6)
                ContactSheetLookRow()
                    .padding(.top, 2)
            } label: {
                Text(moreTitle)
                    .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.easeInOut(duration: 0.15)) { showMore.toggle() } }
            }
            if let collision, !prefixActive {
                Text(collision).font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: hintKey) { await findCollision() }
    }

    private var prefixActive: Bool { !NamePrefix.clean(transfer.namePrefix).isEmpty }

    private var moreTitle: String {
        prefixActive ? "More options  ·  names start with \(NamePrefix.clean(transfer.namePrefix))" : "More options"
    }

    /// Changes whenever what's being copied, or where to, changes.
    private var hintKey: String {
        transfer.sources.map { "\($0.path)|\($0.sized)" }.joined(separator: ";") + "->"
            + transfer.destinations.map(\.path).joined(separator: ";")
    }

    /// Looks (off the main thread) for a camera-named file that is already at the same place in a destination.
    @MainActor
    private func findCollision() async {
        let dests = transfer.destinations.map(\.path)
        guard !dests.isEmpty else { collision = nil; return }
        var rels: [String] = []
        for s in transfer.sources {
            guard let p = transfer.plans[s.path]?.plan else { continue }
            for e in p.entries where e.kind == .file {
                rels.append(e.rel)
                if rels.count >= 4000 { break }
            }
        }
        guard !rels.isEmpty else { collision = nil; return }
        let names = transfer.destinations.map { $0.volumeName.isEmpty ? $0.name : $0.volumeName }
        let hit = await Task.detached(priority: .utility) { () -> (name: String, dest: String)? in
            NamePrefix.firstCollision(rels: rels, destinations: dests)
        }.value
        if Task.isCancelled { return }
        if let hit {
            let where_ = dests.firstIndex(of: hit.dest).map { names[$0] } ?? (hit.dest as NSString).lastPathComponent
            collision = "\(hit.name) is already in \(where_). A prefix under More options keeps both."
        } else {
            collision = nil
        }
    }
}
