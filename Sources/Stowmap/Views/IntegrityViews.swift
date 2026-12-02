import SwiftUI
import AppKit

// Integrity: point it at folders, it checks every file and says which are damaged, where, and
// whether a clean copy exists elsewhere.

struct IntegrityView: View {
    @EnvironmentObject var integrity: IntegrityModel
    @EnvironmentObject var transfer: TransferModel

    private var subtitle: String {
        let s = integrity.snap
        switch integrity.phase {
        case .setup:
            return "Checks every file for damage: video frame by frame, pictures decoded, archives against their own checksums."
        case .running:
            if s.phase == .listing { return "Listing  ·  \(Fmt.count(s.listed)) files found" }
            var parts = ["Checking \(integrity.roots.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))",
                         "\(Fmt.count(s.filesTotal)) files"]
            if s.covered > 0 { parts.append("\(Fmt.count(s.covered)) covered by checksum lists") }
            if integrity.decode { parts.append("decoding every frame") }
            return parts.joined(separator: "  ·  ")
        case .done:
            let took = Fmt.duration((s.finished ?? Date()).timeIntervalSince(s.started))
            let bad = integrity.problems.count
            return "Finished  ·  \(Fmt.count(integrity.items.count)) files in \(took)"
                + (bad > 0 ? "  ·  \(bad) need\(bad == 1 ? "s" : "") attention" : "  ·  nothing wrong")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToolHeader(title: "Integrity", subtitle: subtitle) {
                trailing
                if !transfer.queue.isEmpty { QueueToggle() }
            }
            WithQueue {
                switch integrity.phase {
                case .setup: IntegritySetup()
                case .running: IntegrityRunning()
                case .done: IntegrityResults()
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 30).padding(.bottom, 18)
    }

    @ViewBuilder private var trailing: some View {
        switch integrity.phase {
        case .setup:
            EmptyView()
        case .running:
            if integrity.snap.paused {
                Button { integrity.resume() } label: { Label("Resume", systemImage: "play.fill") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
            } else {
                Button { integrity.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                    .buttonStyle(QuietButtonStyle())
            }
            Button { integrity.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                .buttonStyle(QuietButtonStyle(tint: Theme.bad))
        case .done:
            if let first = integrity.reportPaths.first {
                Button { Finder.reveal(first) } label: { Label("Show Report", systemImage: "doc.richtext") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    .help(integrity.reportPaths.joined(separator: "\n"))
            } else if integrity.writingReport {
                Label("Writing report…", systemImage: "doc.richtext").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
            }
            Menu {
                Button("Save PDF Report…") { integrity.saveReport() }
                Button("Export CSV…") { integrity.exportReport() }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
                .menuStyle(.borderlessButton).fixedSize()
            Button { integrity.reset() } label: { Label("Change Folders", systemImage: "folder") }
                .buttonStyle(QuietButtonStyle())
            Button { integrity.start() } label: { Label("Check Again", systemImage: "checkmark.shield.fill") }
                .buttonStyle(GlowButtonStyle())
        }
    }
}

// MARK: - Setup

private struct IntegritySetup: View {
    @EnvironmentObject var integrity: IntegrityModel
    @EnvironmentObject var transfer: TransferModel

    private var waitingNote: String {
        let n = transfer.waiting(.integrity)
        if n > 0 { return "\(n) check\(n == 1 ? "" : "s") waiting in the queue: each starts when its drive is free." }
        return "Nothing in the folders is changed. Files are only read."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                DropCard(title: "Folders to check", symbol: "checkmark.shield", onDrop: { integrity.add($0, backup: false) }) {
                    folderList(integrity.roots, empty: "Drop project or card folders here,\nor click Add.") { integrity.choose(backup: false) }
                }
                DropCard(title: "Other copies (optional)", symbol: "externaldrive.badge.timemachine", onDrop: { integrity.add($0, backup: true) }) {
                    folderList(integrity.backups, empty: "Cold storage or a second drive.\nDamaged files are looked for here too.") { integrity.choose(backup: true) }
                }
            }
            .frame(height: 190)

            Card(padding: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    CardTitle(text: "How each file is checked", symbol: "list.bullet.rectangle")
                    row("checklist", "Checksum lists first",
                        "An MHL or checksum list in the folder (Stowmap, Silverstack, ShotPut, Hedge) is the strongest proof. Every file it covers is checksummed and compared.")
                    row("film", "Video, frame by frame",
                        "QuickTime and MP4: every frame is found through the file's index and checked against its codec (ProRes, H.264, HEVC, DNx, Motion JPEG). MXF: every packet walked. Finds cut-off recordings, zeroed blocks and broken frames, with the time they play until.")
                    row("photo", "Pictures and documents",
                        "Photos and camera raw files are decoded in full; PNG and ZIP-based files (Resolve .drp) checked against their built-in checksums; Premiere projects unpacked; PDFs opened; Lightroom catalogs and other databases run through an integrity check.")
                    row("doc", "Everything else",
                        "Every byte is read, which finds unreadable sectors and files that are only zeros.")
                    Divider().opacity(0.3)
                    Toggle(isOn: $integrity.decode) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Also decode every video frame").font(.system(size: 12.5, weight: .semibold))
                            Text("Plays each clip through macOS's own decoders, as an editing app would. Much slower; uses the processor.")
                                .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    Toggle(isOn: $integrity.report) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Save a report (PDF) when the check finishes").font(.system(size: 12.5, weight: .semibold))
                            Text("What each file showed, with the footage details and a contact sheet. Saved in the checked folder, or in Documents › Stowmap Reports for camera cards and read-only drives.")
                                .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                        }
                    }
                    .toggleStyle(.checkbox)
                    if integrity.report {
                        ContactSheetLookRow().padding(.leading, 20)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Spacer(minLength: 0)
            HStack {
                Text(waitingNote)
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                Spacer()
                Button { integrity.start() } label: {
                    Label(transfer.isBusy ? "Add to Queue" : "Check Files",
                          systemImage: transfer.isBusy ? "text.badge.plus" : "checkmark.shield.fill")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(GlowButtonStyle())
                .disabled(integrity.roots.isEmpty)
                .opacity(integrity.roots.isEmpty ? 0.45 : 1)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func row(_ symbol: String, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.cyan).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(text).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private func folderList(_ paths: [String], empty: String, add: @escaping () -> Void) -> some View {
        if paths.isEmpty {
            EmptyDrop(symbol: "plus.rectangle.on.folder", text: empty)
        } else {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(paths, id: \.self) { p in
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill").font(.system(size: 12)).foregroundStyle(Theme.cyan)
                            VStack(alignment: .leading, spacing: 1) {
                                Text((p as NSString).lastPathComponent).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                                Text(p).font(.system(size: 10.5)).foregroundStyle(Theme.textTertiary)
                                    .lineLimit(1).truncationMode(.head)
                            }
                            Spacer(minLength: 4)
                            Button { integrity.remove(p) } label: {
                                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.textSecondary)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 6).padding(.vertical, 4)
                        .contentShape(Rectangle())
                        .pathMenu(p)
                    }
                }
            }
        }
        Spacer(minLength: 0)
        Button("Add…", action: add).buttonStyle(QuietButtonStyle())
    }
}

// MARK: - Running

private struct IntegrityRunning: View {
    @EnvironmentObject var integrity: IntegrityModel

    var body: some View {
        let s = integrity.snap
        VStack(spacing: 12) {
            Card(padding: 18) {
                HStack(alignment: .center, spacing: 22) {
                    ring(s)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(speedText).font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                            Text("MB/s").font(.system(size: 14, weight: .semibold, design: .rounded)).foregroundStyle(Theme.textSecondary)
                            Spacer(minLength: 8)
                            if s.paused { Pill(text: "Paused", color: Theme.amber) }
                            Text("whole check").font(.system(size: 10.5)).foregroundStyle(Color.white.opacity(0.4))
                        }
                        SpeedGraph(values: integrity.graph).frame(height: 90).padding(.top, 8).padding(.bottom, 12)
                        HStack(spacing: 0) {
                            cell("Files checked", Fmt.count(s.filesDone), filesNote(s), first: true)
                            cell("Read", Fmt.bytes(s.bytesDone), "of \(Fmt.bytes(s.bytesTotal))")
                            cell("Time left", integrity.eta?.replacingOccurrences(of: " left", with: "")
                                    .replacingOccurrences(of: "about ", with: "") ?? "Working it out",
                                 s.phase == .listing ? "listing first" : "at the current pace")
                            cell("Elapsed", clock(s.started), "\(s.workers) at a time")
                        }
                    }
                }
            }
            if let limit = integrity.limit {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: limit.warning ? "exclamationmark.triangle.fill" : "gauge.with.dots.needle.50percent")
                        .font(.system(size: 13)).foregroundStyle(limit.warning ? Theme.amber : Theme.textSecondary)
                    Text(limit.text).font(.system(size: 12)).foregroundStyle(limit.warning ? Theme.amber : Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
            }
            ForEach(Array(s.current.enumerated()), id: \.offset) { _, c in
                if !c.name.isEmpty { currentRow(c) }
            }
            IntegrityList(live: true)
        }
    }

    private var speedText: String {
        let mb = integrity.speed / 1_000_000
        return mb >= 100 ? String(format: "%.0f", mb) : String(format: "%.1f", mb)
    }

    private func clock(_ start: Date) -> String { clockTime(Date().timeIntervalSince(start)) }

    /// "of 129,040" — and, when the big files are what's left, says so.
    private func filesNote(_ s: IntegrityScan.Snapshot) -> String {
        let left = s.filesTotal - s.filesDone
        if left > 0 && left < 50 && s.fraction < 0.9 {
            return "\(left) large file\(left == 1 ? "" : "s") left, most of the data"
        }
        return "of \(Fmt.count(s.filesTotal))"
    }

    private func ring(_ s: IntegrityScan.Snapshot) -> some View {
        let files = s.filesTotal > 0 ? Double(s.filesDone) / Double(s.filesTotal) : 0
        return ZStack {
            Circle().stroke(Color.white.opacity(0.07), lineWidth: 13).padding(10)
            Circle().trim(from: 0, to: max(0.002, s.fraction))
                .stroke(Theme.brand, style: StrokeStyle(lineWidth: 13, lineCap: .round))
                .rotationEffect(.degrees(-90)).padding(10)
                .animation(.easeOut(duration: 0.4), value: s.fraction)
            Circle().stroke(Color.white.opacity(0.07), lineWidth: 6).padding(26)
            Circle().trim(from: 0, to: max(0.002, files))
                .stroke(Theme.green, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                .rotationEffect(.degrees(-90)).padding(26)
                .animation(.easeOut(duration: 0.4), value: files)
            VStack(spacing: 5) {
                if s.phase == .listing {
                    Text(Fmt.count(s.listed)).font(.system(size: 28, weight: .bold, design: .rounded)).monospacedDigit()
                    Text("files found").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Theme.cyan)
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        Text(String(Int((s.fraction * 100).rounded(.down)))).font(.system(size: 36, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("%").font(.system(size: 16, weight: .semibold, design: .rounded)).foregroundStyle(Theme.textSecondary)
                    }
                    Text("of the data checked").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(Theme.cyan)
                    Text("\(Fmt.count(s.filesDone)) of \(Fmt.count(s.filesTotal)) files").font(.system(size: 11, weight: .medium))
                        .monospacedDigit().foregroundStyle(Theme.green.opacity(0.85))
                        .lineLimit(1).minimumScaleFactor(0.7)
                }
            }
        }
        .frame(width: 200, height: 200)
    }

    private func cell(_ label: String, _ value: String, _ note: String, first: Bool = false) -> some View {
        HStack(spacing: 0) {
            if !first { Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 40).padding(.trailing, 10) }
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textSecondary)
                Text(value).font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(note).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.45)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func currentRow(_ c: IntegrityScan.Current) -> some View {
        let f = c.size > 0 ? Double(c.done) / Double(c.size) : 0
        return HStack(spacing: 10) {
            Image(systemName: "doc.viewfinder.fill").font(.system(size: 12)).foregroundStyle(Theme.cyan).frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(c.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                Text([c.format, c.activity].filter { !$0.isEmpty }.joined(separator: "  ·  "))
                    .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1).monospacedDigit()
            }
            Spacer(minLength: 8)
            MeterBar(fraction: f, color: Theme.cyan, height: 5).frame(width: 160)
            Text(Fmt.bytes(c.size)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                .frame(width: 72, alignment: .trailing)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.07)))
    }
}

// MARK: - Results

private struct IntegrityResults: View {
    @EnvironmentObject var integrity: IntegrityModel

    var body: some View {
        let c = integrity.snap.counts
        VStack(spacing: 12) {
            Card(padding: 16) {
                HStack(spacing: 12) {
                    counter(c[.good] ?? 0, "Good", "proven by checksum or format", Theme.good)
                    counter(c[.readable] ?? 0, "Read only", "readable; no format check for these", Color.white)
                    counter(c[.suspect] ?? 0, "Suspect", "worth a look", Theme.warn)
                    counter(c[.damaged] ?? 0, "Damaged", "broken or unreadable", Theme.bad)
                }
            }
            if let m = integrity.message {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle.fill").foregroundStyle(Theme.cyan)
                    Text(m).font(.system(size: 12)).foregroundStyle(Color.white.opacity(0.85)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
            }
            IntegrityList(live: false)
        }
    }

    private func counter(_ n: Int, _ label: String, _ note: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(Fmt.count(n)).font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                .foregroundStyle(n == 0 && color != Theme.good ? Theme.textSecondary : color)
            Text(label).font(.system(size: 12, weight: .semibold))
            Text(note).font(.system(size: 10.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The list of checked files: problems first, each problem expandable into its other copies.
private struct IntegrityList: View {
    @EnvironmentObject var integrity: IntegrityModel
    var live: Bool

    var body: some View {
        let list = integrity.shown
        Card(padding: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(live ? "Found so far" : "Files").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                    Spacer()
                    chip("Problems \(Fmt.count(integrity.problems.count))", .problems)
                    chip("All \(Fmt.count(integrity.items.count))", .all)
                }
                .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 2)
                if list.isEmpty {
                    Text(integrity.filter == .problems ? (live ? "No problems so far." : "No problems found.") : "Nothing checked yet.")
                        .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary).padding(12)
                    Spacer(minLength: 0)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(list.prefix(2000)) { item in IntegrityRow(item: item) }
                            if list.count > 2000 {
                                Text("Showing the first 2,000. Export the report for the full list.")
                                    .font(.system(size: 11)).foregroundStyle(Theme.textTertiary).padding(10)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func chip(_ text: String, _ f: IntegrityModel.Filter) -> some View {
        let on = integrity.filter == f
        return Button { integrity.filter = f } label: {
            Text(text).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                .foregroundStyle(on ? Color.white : Theme.textSecondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Color.white.opacity(on ? 0.14 : 0.04)))
        }
        .buttonStyle(.plain)
    }
}

private struct IntegrityRow: View {
    @EnvironmentObject var integrity: IntegrityModel
    var item: IntegrityItem
    @State private var hover = false

    var body: some View {
        let f = item.finding
        let open = integrity.expanded.contains(item.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: symbol(f.verdict)).font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(color(f.verdict)).frame(width: 18)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 6) {
                        Text(item.name).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        if item.restoredFrom != nil { Pill(text: "Restored", color: Theme.good) }
                    }
                    Text(f.detail.isEmpty ? f.method : (open && item.isProblem ? "Tap to close" : f.detail))
                        .font(.system(size: 11)).foregroundStyle(item.isProblem && !open ? color(f.verdict) : Theme.textSecondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                Text(item.folder).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.4))
                    .lineLimit(1).truncationMode(.head).frame(width: 170, alignment: .trailing)
                Text(f.format).font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1).frame(width: 190, alignment: .leading)
                Text(Fmt.bytes(item.size)).font(.system(size: 12, weight: .semibold, design: .rounded)).monospacedDigit()
                    .frame(width: 70, alignment: .trailing)
                Group {
                    if hover || open {
                        HStack(spacing: 4) {
                            IconButton(symbol: "magnifyingglass", help: "Show in Finder") { Finder.reveal(item.path) }
                            if item.isProblem {
                                IconButton(symbol: open ? "chevron.up" : "chevron.down", help: "Other copies") { toggle() }
                            }
                        }
                    } else {
                        Color.clear
                    }
                }
                .frame(width: 52, alignment: .trailing)
            }
            if open && item.isProblem { copies }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(Color.white.opacity(open ? 0.06 : (hover ? 0.04 : 0.0001))))
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .onTapGesture { if item.isProblem { toggle() } }
        .pathMenu(item.path)
    }

    private func toggle() {
        if integrity.expanded.contains(item.id) { integrity.expanded.remove(item.id) } else { integrity.expanded.insert(item.id) }
    }

    /// The expanded part of a problem row: what's wrong, where other copies were looked for,
    /// what each one turned out to be, and what can be done.
    @ViewBuilder private var copies: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("What's wrong").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                Text(item.finding.detail).font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                Text("Checked by: \(item.finding.method.lowercased()).").font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Other copies of this file").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                    if item.lookingForCopies || integrity.hunting && item.copies.contains(where: { $0.finding == nil }) {
                        ProgressView().controlSize(.small).scaleEffect(0.6).frame(width: 12, height: 12)
                    }
                }
                Text(searchedText).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(item.copies) { c in copyCard(c) }
                if item.copies.contains(where: \.isClean) {
                    Text("Replace with This Copy puts the good copy where the damaged file was and keeps the damaged one beside it as “\(damagedName)”. Resolve and Premiere keep their links.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 10) {
                    Button { integrity.addBackupAndSearch() } label: { Label("Add a Backup Folder…", systemImage: "folder.badge.plus") }
                        .buttonStyle(QuietButtonStyle())
                        .disabled(integrity.hunting)
                    Text("Have another copy somewhere else, such as cold storage? Add its folder and Stowmap checks it too.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textTertiary).fixedSize(horizontal: false, vertical: true)
                }
            }

            if isPicture && !item.copies.contains(where: \.isClean) && item.finding.verdict == .damaged {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("No good copy?").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                        Text("The part of the picture that still decodes can be saved as a new file beside it. The original isn't touched.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if integrity.restoring.contains(item.path) {
                        ProgressView().controlSize(.small)
                    } else {
                        Button { integrity.salvage(item) } label: { Label("Save What's Readable", systemImage: "bandage") }
                            .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                    }
                }
            }
        }
        .padding(.leading, 28).padding(.top, 4).padding(.bottom, 4)
    }

    /// Where Stowmap looked, in words.
    private var searchedText: String {
        if integrity.phase != .done { return "Looked for once the check finishes." }
        let places = integrity.searchedPlaces
        let whereText = places.isEmpty ? "on the drives you've scanned in Stowmap" : "in " + places.joined(separator: ", ")
        if item.lookingForCopies { return "Looking for files named “\(item.name)” \(whereText)…" }
        if item.copies.isEmpty {
            return "No other file named “\(item.name)” was found \(whereText). Scan the drive that holds your backup in Drives, or add its folder below."
        }
        return "Stowmap looked for files named “\(item.name)” \(whereText), checked each one the same way, and compared it with this file."
    }

    private var isPicture: Bool {
        IntegrityChecker.imageExtensions.contains((item.name as NSString).pathExtension.lowercased())
    }

    private var damagedName: String {
        let stem = (item.name as NSString).deletingPathExtension, ext = (item.name as NSString).pathExtension
        return ext.isEmpty ? "\(stem) (damaged)" : "\(stem) (damaged).\(ext)"
    }

    /// One other copy, with a plain verdict as its headline.
    private func copyCard(_ c: CopyCheck) -> some View {
        let headline: String
        let detail: String
        let tint: Color
        if let f = c.finding {
            if c.sameBytes == true {
                headline = "Identical to the damaged file"
                detail = "Same bytes, so the same damage. It can't replace it."
                tint = Theme.bad
            } else if f.verdict >= .suspect {
                headline = "Also damaged"
                detail = f.detail
                tint = Theme.bad
            } else {
                headline = "Good copy — use this one"
                detail = "Passes every check. It \(c.differences)."
                tint = Theme.good
            }
        } else {
            headline = "Checking this copy…"
            detail = "Reading it the same way and comparing it with the damaged file."
            tint = Theme.textSecondary
        }
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: c.finding == nil ? "hourglass" : (tint == Theme.good ? "checkmark.circle.fill" : "xmark.circle.fill"))
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(headline).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(tint)
                HStack(spacing: 6) {
                    DriveLabel(name: c.volume)
                    Text(c.path).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.head)
                }
                Text(detail).font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button("Show in Finder") { Finder.reveal(c.path) }.buttonStyle(QuietButtonStyle())
            if c.isClean {
                if integrity.restoring.contains(item.path) {
                    ProgressView().controlSize(.small).frame(width: 90)
                } else {
                    Button { integrity.restore(item, from: c) } label: { Label("Replace with This Copy", systemImage: "arrow.uturn.backward") }
                        .buttonStyle(GlowButtonStyle())
                        .help("Copies this good file into the damaged file's place, verifies it, and keeps the damaged one beside it")
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(tint == Theme.good ? Theme.good.opacity(0.07) : Color.white.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(tint == Theme.good ? Theme.good.opacity(0.25) : Color.white.opacity(0.06), lineWidth: 1))
        .pathMenu(c.path)
    }

    private func symbol(_ v: IntegrityVerdict) -> String {
        switch v {
        case .good: return "checkmark.circle.fill"
        case .readable: return "eye.circle"
        case .suspect: return "exclamationmark.triangle.fill"
        case .damaged: return "xmark.octagon.fill"
        }
    }

    private func color(_ v: IntegrityVerdict) -> Color {
        switch v {
        case .good: return Theme.good
        case .readable: return Theme.textSecondary
        case .suspect: return Theme.warn
        case .damaged: return Theme.bad
        }
    }
}

/// A small drive name tag.
private struct DriveLabel: View {
    var name: String
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "externaldrive.fill").font(.system(size: 9))
            Text(name.isEmpty ? "Drive" : name).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
        }
        .foregroundStyle(Theme.cyan)
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Capsule().fill(Theme.cyan.opacity(0.12)))
        .frame(maxWidth: 140, alignment: .leading)
    }
}
