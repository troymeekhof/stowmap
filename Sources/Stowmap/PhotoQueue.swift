import SwiftUI
import AppKit

// JPEG jobs in the shared queue, run like proxy jobs ("external" jobs): the queue decides when one starts
// (it waits while another job is using the same drive), this runs it and reports back.

extension PhotoSettings {
    private static let defaultsKey = "copyPhotos"

    /// The choices last used.
    static func saved() -> PhotoSettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(PhotoSettings.self, from: data) else { return PhotoSettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
    }

    /// Where the JPEGs go, for job details.
    var placeText: String {
        outputFolder.map { "in \(($0 as NSString).lastPathComponent)" } ?? "JPEG folder beside each photo"
    }
}

/// Runs one JPEG job at a time for the queue and keeps what each job made.
@MainActor
final class PhotoJobs: ObservableObject {
    static let shared = PhotoJobs()

    @Published private(set) var runningID: UUID?
    @Published private(set) var progress = PhotoMaker.Progress()
    @Published private(set) var eta: String?
    @Published private(set) var results: [UUID: [PhotoResult]] = [:]

    weak var queue: TransferModel?
    private var maker: PhotoMaker?
    private var timer: Timer?
    private var workStarted: Date?

    var runner: TransferModel.Runner {
        TransferModel.Runner(start: { [weak self] job in self?.begin(job) },
                             stop: { [weak self] in self?.stop() },
                             pause: nil, resume: nil)
    }

    func begin(_ job: QueueJob) {
        let id = job.id
        let roots = job.roots
        let maker = PhotoMaker(settings: job.options.photos)
        self.maker = maker
        runningID = id
        progress = PhotoMaker.Progress()
        eta = nil
        workStarted = nil
        results[id] = []
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = PhotoMaker.photos(under: roots, keepGoing: { !maker.isCancelled })
            let made = maker.run(found)
            let stopped = maker.isCancelled
            Task { @MainActor in self?.finished(id, made, stopped: stopped) }
        }
    }

    func stop() { maker?.cancel() }

    private func tick() {
        guard let maker, let id = runningID else { return }
        let p = maker.progress
        progress = p
        results[id] = maker.results
        let line: String
        if p.listing {
            line = "Finding raw photos"
        } else {
            if workStarted == nil { workStarted = Date() }
            eta = ETA.text(started: workStarted, fraction: p.overall)
            let n = p.count == 0 ? "No raw photos" : "Photo \(min(p.done + 1, p.count)) of \(p.count)"
            line = [n, Fmt.pct(p.overall), eta].compactMap { $0 }.joined(separator: "  ·  ")
        }
        queue?.externalProgress(id, fraction: p.overall, bytes: 0, line: line, speed: 0, eta: eta, paused: false)
    }

    private func finished(_ id: UUID, _ made: [PhotoResult], stopped: Bool) {
        timer?.invalidate()
        timer = nil
        maker = nil
        runningID = nil
        eta = nil
        results[id] = made
        queue?.externalFinished(id, state: Self.state(made, stopped: stopped), summary: Self.summary(made, stopped: stopped))
    }

    nonisolated static func state(_ made: [PhotoResult], stopped: Bool) -> QueueJob.State {
        if stopped { return .stopped }
        return made.contains { $0.outcome == .failed || $0.outcome == .unsupported } ? .attention : .done
    }

    /// "12 JPEGs made, 3 already had one, 1 couldn't be made"
    nonisolated static func summary(_ made: [PhotoResult], stopped: Bool) -> String {
        func count(_ o: PhotoResult.Outcome) -> Int { made.filter { $0.outcome == o }.count }
        let good = count(.made), had = count(.alreadyHad), bad = count(.failed) + count(.unsupported)
        var parts = ["\(Fmt.count(good)) JPEG\(good == 1 ? "" : "s") made"]
        if had > 0 { parts.append("\(Fmt.count(had)) already had one") }
        if bad > 0 { parts.append("\(Fmt.count(bad)) couldn't be made") }
        if stopped { return "Stopped, " + parts[0] }
        if good + had + bad == 0 {
            return made.isEmpty ? "No raw photos found" : "No raw photos found (CinemaDNG clips are skipped)"
        }
        return parts.joined(separator: ", ")
    }
}

extension TransferModel {
    /// Picks folders (or raw files) and lines up JPEGs for them, using the settings chosen on the Proxies screen.
    func choosePhotoFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Make JPEGs"
        panel.message = "Choose folders of raw photos. Each JPEG goes in a JPEG folder beside its photo, unless you chose a folder."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        enqueuePhotos(urls: panel.urls)
    }

    /// JPEGs for dropped or chosen folders and files.
    func enqueuePhotos(urls: [URL]) {
        let roots = urls.map { $0.standardizedFileURL.path }
        guard !roots.isEmpty else { return }
        let names = roots.map { ($0 as NSString).lastPathComponent }
        enqueuePhotos(roots: roots, settings: photos,
                      title: names.count == 1 ? "JPEGs for \(names[0])" : "JPEGs for \(names.count) folders")
    }

    /// Lets the user pick the folder all JPEGs go in. Returns false when cancelled.
    @discardableResult
    func choosePhotoOutputFolder() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save JPEGs Here"
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        photos.outputFolder = url.standardizedFileURL.path
        return true
    }
}
