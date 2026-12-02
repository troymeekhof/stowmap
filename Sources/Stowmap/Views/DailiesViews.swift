import SwiftUI
import AppKit

// Dailies: the option row in the copy form, the settings pane on the Proxies & Dailies screen, the folder
// menu (with synced cloud folders as quick choices) and the job shown from the queue.

extension DailiesSettings {
    /// "Files here upload with your Google Drive app." for a synced folder.
    var cloudNote: String? {
        CloudFolders.service(for: basePath).map { $0 == "cloud" ? "Files here upload with your sync app." : "Files here upload with your \($0) app." }
    }

    /// "Movies › Stowmap Dailies › 2026-12-02"-style short place name.
    var placeTitle: String {
        let name = (basePath as NSString).lastPathComponent
        let parent = ((basePath as NSString).deletingLastPathComponent as NSString).lastPathComponent
        var title = parent.isEmpty || parent == "/" ? name : "\(parent) › \(name)"
        if let service = CloudFolders.service(for: basePath), service != "cloud" { title = "\(service) › \(name)" }
        return datedFolder ? title + " › today" : title
    }
}

/// Where dailies are saved: Movies, a synced cloud folder, or any folder.
struct DailiesFolderMenu: View {
    @Binding var settings: DailiesSettings
    @State private var clouds: [CloudFolders.Place] = []

    var body: some View {
        Menu {
            Button("Movies › Stowmap Dailies") { settings.base = "" }
            if !clouds.isEmpty {
                Section("Synced folders (uploaded by their own app)") {
                    ForEach(clouds) { c in
                        Button(c.label) { settings.base = (c.path as NSString).appendingPathComponent("Stowmap Dailies") }
                    }
                }
            }
            Divider()
            Button("Choose Folder…") {
                if let p = TransferModel.chooseDailiesBase(current: settings.basePath) { settings.base = p }
            }
            Toggle("A folder for each day", isOn: $settings.datedFolder)
        } label: {
            Label(settings.placeTitle, systemImage: CloudFolders.service(for: settings.basePath) == nil ? "folder" : "icloud")
                .font(.system(size: 12))
                .lineLimit(1).truncationMode(.middle)
        }
        .frame(maxWidth: 260, alignment: .leading)      // a long folder name truncates instead of pushing past the card
        .help(settings.outputFolder())
        .onAppear { clouds = CloudFolders.list() }
    }
}

/// "Make dailies for review" in the copy form.
struct DailiesOptionRow: View {
    @EnvironmentObject var transfer: TransferModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("Make dailies for review", isOn: $transfer.dailies.enabled)
                    .toggleStyle(.checkbox)
                    .help("After the copy is verified, make an H.264 review copy of each clip with the look and burn-ins")
                if transfer.dailies.enabled {
                    LookMenu(setting: $transfer.dailies.look)
                    DailiesFolderMenu(settings: $transfer.dailies)
                    TextField("Burn-in text", text: $transfer.dailies.text)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: 120)
                        .help("Shown top right on every daily, e.g. For review")
                }
                Spacer(minLength: 0)
                Button { transfer.chooseDailiesFolders() } label: { Label("Make Dailies…", systemImage: "play.rectangle") }
                    .buttonStyle(QuietButtonStyle())
                    .help("Make dailies for clips already on a drive, with the settings chosen here")
            }
            if transfer.dailies.enabled {
                Text((["H.264 with the clip name and timecode burned in. Resolve proxies are never changed."]
                      + [transfer.dailies.cloudNote].compactMap { $0 }).joined(separator: " "))
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 12))
    }
}

/// The Dailies half of the Proxies & Dailies screen.
struct DailiesPane: View {
    @EnvironmentObject var transfer: TransferModel
    @ObservedObject private var jobs = DailiesJobs.shared

    private var dailyJobs: [QueueJob] { transfer.queue.filter { $0.kind == .dailies } }
    private var current: QueueJob? { dailyJobs.first { $0.state == .running } ?? dailyJobs.last }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                DropCard(title: "Clips", symbol: "film", onDrop: { urls in
                    transfer.enqueueDailies(roots: urls.map { $0.standardizedFileURL.path })
                }) {
                    EmptyDrop(symbol: "play.rectangle", text: "Drop folders of clips here,\nor click Choose Folders.")
                        .frame(minHeight: 150)
                }
                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        CardTitle(text: "Settings", symbol: "slider.horizontal.3")
                        row("Look") { LookMenu(setting: $transfer.dailies.look) }
                        row("Save in") { DailiesFolderMenu(settings: $transfer.dailies) }
                        row("Text") {
                            TextField("For review", text: $transfer.dailies.text)
                                .textFieldStyle(.roundedBorder).font(.system(size: 12)).frame(width: 150)
                        }
                        HStack(spacing: 12) {
                            Toggle("Clip name", isOn: $transfer.dailies.burnName)
                            Toggle("Timecode", isOn: $transfer.dailies.burnTimecode)
                            Toggle("Date", isOn: $transfer.dailies.burnDate)
                        }
                        .toggleStyle(.checkbox).font(.system(size: 12))
                        Toggle("Also make them after every verified copy", isOn: $transfer.dailies.enabled)
                            .toggleStyle(.checkbox).font(.system(size: 12))
                        Text((["H.264 up to 1920 wide with stereo sound, saved as <clip name>.mp4. Camera raw is skipped."]
                              + [transfer.dailies.cloudNote].compactMap { $0 }).joined(separator: " "))
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(width: 330)
            }
            Group {
                if let job = current {
                    DailiesJobView(job: job)
                } else {
                    Card(padding: 14) {
                        Text("Dailies you start show here, and in the Copy & Verify queue.")
                            .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func row<P: View>(_ title: String, @ViewBuilder _ content: () -> P) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).frame(width: 52, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }
}

/// A dailies job picked in the queue: live progress while it runs, then what happened to each clip.
struct DailiesJobView: View {
    var job: QueueJob
    var body: some View { DailiesJobPanel(job: job, jobs: DailiesJobs.shared) }
}

private struct DailiesJobPanel: View {
    @EnvironmentObject var transfer: TransferModel
    var job: QueueJob
    @ObservedObject var jobs: DailiesJobs

    var body: some View {
        let live = job.state == .running && jobs.runningID == job.id
        let results = jobs.results[job.id] ?? []
        let folder = jobs.folders[job.id] ?? job.dailies.folder
        VStack(spacing: 14) {
            Card(padding: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(job.title).font(.system(size: 20, weight: .bold, design: .rounded)).lineLimit(1)
                        Spacer(minLength: 8)
                        if !folder.isEmpty, FileManager.default.fileExists(atPath: folder) {
                            Button { Finder.open(folder) } label: { Label("Open Folder", systemImage: "folder") }
                                .buttonStyle(QuietButtonStyle())
                        }
                        if job.state == .running {
                            Button { transfer.stop(job.id) } label: { Label("Stop", systemImage: "stop.fill") }
                                .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                                .help("Stop making dailies. Finished ones are kept; the one in progress is removed.")
                        } else if job.state == .waiting {
                            Button { transfer.remove(job.id) } label: { Label("Take Out of the Queue", systemImage: "xmark") }
                                .buttonStyle(QuietButtonStyle())
                        }
                    }
                    Text(job.detail).font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    if live {
                        let p = jobs.progress
                        if p.listing {
                            Text("Finding video clips…").font(.system(size: 13, weight: .semibold))
                        } else if p.clipCount > 0 {
                            Text("Clip \(min(p.clipIndex + 1, p.clipCount)) of \(p.clipCount): \(p.clipName)")
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            MeterBar(fraction: p.clipFraction, color: Theme.cyan, height: 5)
                            Text(["All clips \(Fmt.pct(p.overall))", jobs.eta].compactMap { $0 }.joined(separator: "  ·  "))
                                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                            MeterBar(fraction: p.overall, color: Theme.green, height: 5)
                        }
                    } else if job.state == .waiting {
                        Text(job.after != nil ? "Waiting for the copy to be verified. It starts by itself."
                                              : "Waiting for a drive that another job is using. It starts by itself.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    } else if !job.summary.isEmpty {
                        Text(job.summary).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(job.state == .attention ? Theme.warn : Color.white)
                    }
                    if !folder.isEmpty {
                        Text(([(folder as NSString).abbreviatingWithTildeInPath] + [job.dailies.cloudNote].compactMap { $0 })
                                .joined(separator: "  ·  "))
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !results.isEmpty {
                Card(padding: 8) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(results) { r in row(r) }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxHeight: .infinity)
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    private func row(_ r: DailyResult) -> some View {
        let (symbol, color) = look(r.outcome)
        return HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(r.output.map { ($0 as NSString).lastPathComponent } ?? r.name)
                    .font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(r.note).font(.system(size: 10.5)).foregroundStyle(Theme.textTertiary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Show Clip in Finder") { Finder.reveal(r.clip) }
            if let out = r.output, FileManager.default.fileExists(atPath: out) {
                Button("Show Daily in Finder") { Finder.reveal(out) }
                Button("Play Daily") { Finder.open(out) }
            }
        }
    }

    private func look(_ o: DailyResult.Outcome) -> (String, Color) {
        switch o {
        case .made: return ("checkmark.circle.fill", Theme.good)
        case .native: return ("film", Theme.cyan)
        case .unreadable: return ("questionmark.circle", Theme.amber)
        case .failed: return ("exclamationmark.triangle.fill", Theme.warn)
        case .stopped: return ("stop.circle", Theme.amber)
        }
    }
}
