import SwiftUI
import UniformTypeIdentifiers

// JPEGs from raw photos: the option row in the copy form, the card on the Proxies screen, and the job shown
// from the queue.

/// "Make JPEGs from raw photos" in the copy form.
struct PhotoOptionRow: View {
    @EnvironmentObject var transfer: TransferModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Toggle("Make JPEGs from raw photos", isOn: $transfer.photos.enabled)
                    .toggleStyle(.checkbox)
                    .help("After the copy is verified, make a JPEG of each raw photo on the first destination")
                if transfer.photos.enabled {
                    PhotoSizePicker(selection: $transfer.photos.size)
                    PhotoQualityPicker(selection: $transfer.photos.quality)
                }
                Spacer(minLength: 0)
            }
            if transfer.photos.enabled {
                Text("Saved " + place + ", with the camera's own colour and settings.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
            }
        }
        .font(.system(size: 12))
    }

    private var place: String {
        guard let f = transfer.photos.outputFolder else { return "in a JPEG folder beside each raw photo" }
        return "in " + (f as NSString).lastPathComponent
    }
}

struct PhotoSizePicker: View {
    @Binding var selection: PhotoSettings.Size
    var body: some View {
        Picker("", selection: $selection) {
            ForEach(PhotoSettings.Size.allCases) { Text($0.title).tag($0) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize()
    }
}

struct PhotoQualityPicker: View {
    @Binding var selection: Double
    var body: some View {
        Picker("", selection: $selection) {
            ForEach(PhotoSettings.qualities, id: \.self) { Text(PhotoSettings.qualityTitle($0)).tag($0) }
        }
        .labelsHidden().pickerStyle(.menu).fixedSize()
    }
}

/// The card on the Proxies screen: drop or choose folders of raw photos, the settings, and the current or
/// last JPEG job in one line (the full list opens in the Copy & Verify queue).
struct PhotoJPEGSection: View {
    @EnvironmentObject var transfer: TransferModel
    @EnvironmentObject var model: AppModel
    @ObservedObject private var jobs = PhotoJobs.shared
    @State private var targeted = false

    private var photoJobs: [QueueJob] { transfer.queue.filter { $0.kind == .photos } }
    private var current: QueueJob? { photoJobs.first { $0.state == .running } ?? photoJobs.last }

    var body: some View {
        Card(padding: 12) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 10) {
                    CardTitle(text: "JPEGs from raw photos", symbol: "camera.aperture")
                    Spacer(minLength: 6)
                    PhotoSizePicker(selection: $transfer.photos.size)
                    PhotoQualityPicker(selection: $transfer.photos.quality)
                    Picker("", selection: $transfer.photos.color) {
                        ForEach(PhotoSettings.ColorSpace.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().pickerStyle(.menu).fixedSize()
                    .help("sRGB for the web and most screens; Display P3 keeps more colour for Apple screens")
                    placeMenu
                    Button { transfer.choosePhotoFolders() } label: { Label("Choose Folders…", systemImage: "folder.badge.plus") }
                        .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
                }
                status
                Toggle("Also make them after every verified copy", isOn: $transfer.photos.enabled)
                    .toggleStyle(.checkbox).font(.system(size: 12))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Theme.brand, style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
            droppedURLs(providers) { urls in transfer.enqueuePhotos(urls: urls) }
            return true
        }
    }

    private var placeMenu: some View {
        Menu {
            Button((transfer.photos.outputFolder == nil ? "✓ " : "") + "A JPEG folder beside each photo") {
                transfer.photos.outputFolder = nil
            }
            if let f = transfer.photos.outputFolder {
                Button("✓ " + (f as NSString).lastPathComponent) { Finder.reveal(f) }
            }
            Divider()
            Button("Choose a Folder…") { transfer.choosePhotoOutputFolder() }
        } label: {
            Text(transfer.photos.outputFolder.map { "In " + ($0 as NSString).lastPathComponent } ?? "Beside each photo")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .help(transfer.photos.outputFolder ?? "Each JPEG goes in a JPEG folder beside its raw photo")
    }

    @ViewBuilder private var status: some View {
        if let job = current {
            let live = job.state == .running && jobs.runningID == job.id
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(line(job, live: live))
                        .font(.system(size: 12.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(job.state == .attention ? Theme.warn : Color.white)
                    if live { MeterBar(fraction: jobs.progress.overall, color: Theme.green, height: 4) }
                }
                Spacer(minLength: 8)
                if job.state == .running {
                    Button { transfer.stop(job.id) } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                        .help("Stop making JPEGs. Finished JPEGs are kept; any in progress are removed.")
                }
                Button("Show") {
                    transfer.inspectID = job.id
                    model.pane = .copy
                }
                .buttonStyle(QuietButtonStyle())
                .help("Show this job and each photo's result in the Copy & Verify queue")
            }
        } else {
            Text("Drop folders of raw photos here (DNG, CR3, NEF, ARW, RAF and more). Each JPEG is developed with the "
                 + "camera's own settings and keeps the photo's EXIF and GPS.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func line(_ job: QueueJob, live: Bool) -> String {
        if live {
            let p = jobs.progress
            if p.listing { return "\(job.title): finding raw photos…" }
            let n = p.count == 0 ? "No raw photos" : "Photo \(min(p.done + 1, p.count)) of \(p.count): \(p.name)"
            return [n, Fmt.pct(p.overall), jobs.eta].compactMap { $0 }.joined(separator: "  ·  ")
        }
        switch job.state {
        case .waiting:
            return job.after != nil ? "\(job.title): waits for its copy to verify" : "\(job.title): waiting for a drive another job is using"
        case .running: return "\(job.title): starting…"
        case .done, .attention, .stopped: return "\(job.title): \(job.summary)"
        }
    }
}

/// A JPEG job picked in the queue: live progress while it runs, then what happened to each photo.
struct PhotoJobView: View {
    var job: QueueJob
    var body: some View { PhotoJobPanel(job: job, jobs: PhotoJobs.shared) }
}

private struct PhotoJobPanel: View {
    @EnvironmentObject var transfer: TransferModel
    var job: QueueJob
    @ObservedObject var jobs: PhotoJobs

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
                                .help("Stop making JPEGs. Finished JPEGs are kept; any in progress are removed.")
                        } else if job.state == .waiting {
                            Button { transfer.remove(job.id) } label: { Label("Take Out of the Queue", systemImage: "xmark") }
                                .buttonStyle(QuietButtonStyle())
                        }
                    }
                    Text(job.detail).font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    if live {
                        let p = jobs.progress
                        if p.listing {
                            Text("Finding raw photos…").font(.system(size: 13, weight: .semibold))
                        } else if p.count > 0 {
                            Text("Photo \(min(p.done + 1, p.count)) of \(p.count): \(p.name)")
                                .font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                            Text(["All photos \(Fmt.pct(p.overall))", jobs.eta].compactMap { $0 }.joined(separator: "  ·  "))
                                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Theme.textSecondary)
                            MeterBar(fraction: p.overall, color: Theme.green, height: 5)
                        }
                    } else if job.state == .waiting {
                        Text(job.after != nil ? "Waits for its copy to verify, then starts by itself."
                                              : "Waiting for a drive that another job is using. It starts by itself.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    } else if !job.summary.isEmpty {
                        Text(job.summary).font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(job.state == .attention ? Theme.warn : Color.white)
                    }
                    Text("Developed with the camera's defaults: as-shot white balance, default exposure, and lens "
                         + "correction where macOS knows the lens. EXIF, GPS and IPTC are copied. The raw files are never changed.")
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

    private func row(_ r: PhotoResult) -> some View {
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
            Button(r.outcome == .skipped ? "Show Folder in Finder" : "Show Photo in Finder") { Finder.reveal(r.raw) }
            if let j = r.jpeg, FileManager.default.fileExists(atPath: j) {
                Button("Show JPEG in Finder") { Finder.reveal(j) }
            }
        }
    }

    private func look(_ o: PhotoResult.Outcome) -> (String, Color) {
        switch o {
        case .made: return ("checkmark.circle.fill", Theme.good)
        case .alreadyHad: return ("checkmark.circle", Theme.textSecondary)
        case .skipped: return ("film", Theme.cyan)
        case .unsupported: return ("questionmark.circle", Theme.amber)
        case .failed: return ("exclamationmark.triangle.fill", Theme.warn)
        case .stopped: return ("stop.circle", Theme.amber)
        }
    }
}
