import SwiftUI

// Rail screens for two 1.7 tools that otherwise live inside other screens:
// Proxies & Dailies (also Copy & Verify options) and Test Drive (also on a drive's right-click menu).

/// Proxies for DaVinci Resolve: pick or drop folders of clips; each proxy goes in a Proxy folder beside its clip.
/// Dailies (review copies with the look and burn-ins, Views/DailiesViews.swift) share the screen.
struct ProxiesView: View {
    @EnvironmentObject var transfer: TransferModel
    @ObservedObject private var jobs = ProxyJobs.shared
    @AppStorage("proxiesPaneMode") private var mode = 0       // 0 proxies, 1 dailies, 2 JPEGs from raw photos

    private var title: String { ["Proxies", "Dailies", "JPEGs from Raw"][min(max(mode, 0), 2)] }
    private var subtitle: String {
        switch mode {
        case 1: return "Review copies with the look and burn-ins, to send or watch anywhere."
        case 2: return "Develop raw photos to JPEGs with the camera's own colour, saved beside each raw."
        default: return "Small edit copies of your clips that DaVinci Resolve links on import."
        }
    }

    private var proxyJobs: [QueueJob] { transfer.queue.filter { $0.kind == .proxies } }
    /// The running proxy job, else the newest one.
    private var current: QueueJob? {
        proxyJobs.first { $0.state == .running } ?? proxyJobs.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToolHeader(title: title, subtitle: subtitle) {
                Button {
                    switch mode {
                    case 1: transfer.chooseDailiesFolders()
                    case 2: transfer.choosePhotoFolders()
                    default: transfer.chooseProxyFolders()
                    }
                } label: { Label("Choose Folders…", systemImage: "folder.badge.plus") }
                    .buttonStyle(GlowButtonStyle())
            }
            Picker("", selection: $mode) {
                Text("Proxies for Resolve").tag(0)
                Text("Dailies").tag(1)
                Text("JPEGs from Raw").tag(2)
            }
            .labelsHidden().pickerStyle(.segmented).fixedSize()
            if mode == 1 {
                DailiesPane()
            } else if mode == 2 {
                PhotoJPEGSection()
                Spacer(minLength: 0)
            } else {
                proxiesBody
            }
        }
        .padding(.horizontal, 22).padding(.top, 30).padding(.bottom, 18)
    }

    private var proxiesBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                DropCard(title: "Clips", symbol: "film", onDrop: { urls in
                    let roots = urls.map { $0.standardizedFileURL.path }
                    guard !roots.isEmpty else { return }
                    let names = roots.map { ($0 as NSString).lastPathComponent }
                    transfer.enqueueProxies(roots: roots, settings: transfer.proxies,
                                            title: names.count == 1 ? "Proxies for \(names[0])" : "Proxies for \(names.count) folders")
                }) {
                    EmptyDrop(symbol: "film.stack", text: "Drop folders of clips here,\nor click Choose Folders.")
                        .frame(minHeight: 150)
                }
                Card(padding: 14) {
                    VStack(alignment: .leading, spacing: 12) {
                        CardTitle(text: "Settings", symbol: "slider.horizontal.3")
                        row("Size") {
                            Picker("", selection: $transfer.proxies.size) {
                                ForEach(ProxySettings.Size.allCases) { Text($0.title).tag($0) }
                            }.labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                        row("Codec") {
                            Picker("", selection: $transfer.proxies.codec) {
                                ForEach(ProxySettings.Codec.allCases) { Text($0.title).tag($0) }
                            }.labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                        Toggle("Also make them after every verified copy", isOn: $transfer.proxies.enabled)
                            .toggleStyle(.checkbox).font(.system(size: 12))
                        Text("Each proxy is saved as Proxy/<clip name>.mov beside its clip, with the same timecode, "
                             + "length and sound. Camera raw (BRAW, R3D, ARRIRAW) is skipped; Resolve plays it as it is.")
                            .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(width: 330)
            }
            Group {
                if let job = current {
                    ProxyJobView(job: job)
                } else {
                    Card(padding: 14) {
                        Text("Proxies you start show here, and in the Copy & Verify queue.")
                            .font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
    }

    private func row<P: View>(_ title: String, @ViewBuilder _ picker: () -> P) -> some View {
        HStack {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).frame(width: 46, alignment: .leading)
            picker()
            Spacer(minLength: 0)
        }
    }
}

/// Test Drive: every drive with its last result and a button that opens the speed and health test.
struct TestDriveView: View {
    @EnvironmentObject var model: AppModel
    @State private var history: [DriveTestRecord] = []

    private var drives: [Volume] { model.volumes.filter { $0.kind != .folder } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToolHeader(title: "Test Drive",
                       subtitle: "How fast each drive reads and writes, which codecs it can keep up with, and its health.") {
                EmptyView()
            }
            Card(padding: 8) {
                if drives.isEmpty {
                    Text("No drives found.").font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 80)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(drives) { v in driveRow(v) }
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .padding(.horizontal, 22).padding(.top, 30).padding(.bottom, 18)
        .onAppear { history = DriveTestHistory.load() }
        .onReceive(DriveCheckCenter.shared.$volume) { v in
            if v == nil { history = DriveTestHistory.load() }      // the test sheet closed: show the new result
        }
    }

    private func driveRow(_ v: Volume) -> some View {
        let last = DriveTestHistory.records(for: DriveTestHistory.key(for: v), in: history).first
        return HStack(spacing: 12) {
            Image(systemName: icon(v)).font(.system(size: 18)).foregroundStyle(Theme.textSecondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(v.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(last.map { DriveTestHistory.lastLine($0) } ?? "\(v.kindLabel)  ·  not tested yet")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            Button { DriveCheckCenter.shared.open(v) } label: { Label("Test", systemImage: "speedometer") }
                .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.03)))
    }

    private func icon(_ v: Volume) -> String {
        switch v.kind {
        case .boot, .internalDrive: return "internaldrive.fill"
        case .external: return "externaldrive.fill"
        case .network: return "network"
        case .folder: return "folder.fill"
        }
    }
}
