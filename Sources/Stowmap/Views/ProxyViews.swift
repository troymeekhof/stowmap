import SwiftUI

// Proxies for DaVinci Resolve: the option row in the copy form and the job shown from the queue.

/// "Make proxies for DaVinci Resolve" in the copy form, plus a button to make proxies for folders already on a drive.
struct ProxyOptionRow: View {
    @EnvironmentObject var transfer: TransferModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("Make proxies for DaVinci Resolve", isOn: $transfer.proxies.enabled)
                    .toggleStyle(.checkbox)
                    .help("After the copy is verified, make a proxy of each video clip on the first destination")
                if transfer.proxies.enabled {
                    Picker("", selection: $transfer.proxies.size) {
                        ForEach(ProxySettings.Size.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    Picker("", selection: $transfer.proxies.codec) {
                        ForEach(ProxySettings.Codec.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                }
                Spacer(minLength: 0)
                Button { transfer.chooseProxyFolders() } label: { Label("Make Proxies…", systemImage: "film") }
                    .buttonStyle(QuietButtonStyle())
                    .help("Make proxies for clips already on a drive, with the size and codec chosen here")
            }
            if transfer.proxies.enabled {
                Text("Saved in a Proxy folder beside each clip. Resolve links them on import.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 12))
    }
}

/// A proxy job picked in the queue: live progress while it runs, then what happened to each clip.
struct ProxyJobView: View {
    var job: QueueJob
    var body: some View { ProxyJobPanel(job: job, jobs: ProxyJobs.shared) }
}

private struct ProxyJobPanel: View {
    @EnvironmentObject var transfer: TransferModel
    var job: QueueJob
    @ObservedObject var jobs: ProxyJobs

    var body: some View {
        let live = job.state == .running && jobs.runningID == job.id
        let results = jobs.results[job.id] ?? []
        VStack(spacing: 14) {
            Card(padding: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(job.title).font(.system(size: 20, weight: .bold, design: .rounded)).lineLimit(1)
                        Spacer(minLength: 8)
                        if job.state == .running {
                            Button { transfer.stop(job.id) } label: { Label("Stop", systemImage: "stop.fill") }
                                .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                                .help("Stop making proxies. Finished proxies are kept; the one in progress is removed.")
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
                        Text("Waiting for a drive that another job is using. It starts by itself.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    } else if !job.summary.isEmpty {
                        Text(job.summary).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(job.state == .attention ? Theme.warn : Color.white)
                    }
                    Text("Resolve links a proxy when it sits in a Proxy folder beside the clip with the same name, timecode and length. If a clip shows no proxy, right-click it in the Media Pool, choose Link Proxy Media, and pick its Proxy folder.")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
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

    private func row(_ r: ProxyResult) -> some View {
        let (symbol, color) = look(r.outcome)
        return HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(color).frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(r.name).font(.system(size: 12.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Text(r.note).font(.system(size: 10.5)).foregroundStyle(Theme.textTertiary).lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Show Clip in Finder") { Finder.reveal(r.clip) }
            if r.outcome == .made || r.outcome == .alreadyHad, let p = ProxyMaker.existingProxy(for: r.clip) {
                Button("Show Proxy in Finder") { Finder.reveal(p) }
            }
        }
    }

    private func look(_ o: ProxyResult.Outcome) -> (String, Color) {
        switch o {
        case .made: return ("checkmark.circle.fill", Theme.good)
        case .alreadyHad: return ("checkmark.circle", Theme.textSecondary)
        case .native: return ("film", Theme.cyan)
        case .unreadable: return ("questionmark.circle", Theme.amber)
        case .failed: return ("exclamationmark.triangle.fill", Theme.warn)
        case .stopped: return ("stop.circle", Theme.amber)
        }
    }
}
