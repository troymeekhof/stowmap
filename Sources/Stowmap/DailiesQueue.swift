import SwiftUI
import AppKit

// Dailies jobs in the shared queue, run like proxies ("external" jobs): the queue decides when one starts,
// this runs it and reports back. See Dailies.swift for the encoder.

/// Runs one dailies job at a time for the queue and keeps what each job made.
@MainActor
final class DailiesJobs: ObservableObject {
    static let shared = DailiesJobs()

    @Published private(set) var runningID: UUID?
    @Published private(set) var progress = DailiesMaker.Progress()
    @Published private(set) var eta: String?
    @Published private(set) var results: [UUID: [DailyResult]] = [:]
    @Published private(set) var folders: [UUID: String] = [:]

    weak var queue: TransferModel?
    private var maker: DailiesMaker?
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
        let folder = job.dailies.folder.isEmpty ? job.dailies.outputFolder() : job.dailies.folder
        let maker = DailiesMaker(settings: job.dailies, folder: folder)
        self.maker = maker
        runningID = id
        progress = DailiesMaker.Progress()
        eta = nil
        workStarted = nil
        results[id] = []
        folders[id] = folder
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let clips = DailiesMaker.clips(under: roots, folder: folder, keepGoing: { !maker.isCancelled })
            let made = maker.run(clips)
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
            line = "Finding clips"
        } else {
            if workStarted == nil { workStarted = Date() }
            eta = ETA.text(started: workStarted, fraction: p.overall)
            let n = p.clipCount == 0 ? "No clips" : "Clip \(min(p.clipIndex + 1, p.clipCount)) of \(p.clipCount)"
            line = [n, Fmt.pct(p.overall), eta].compactMap { $0 }.joined(separator: "  ·  ")
        }
        queue?.externalProgress(id, fraction: p.overall, bytes: 0, line: line, speed: 0, eta: eta, paused: false)
    }

    private func finished(_ id: UUID, _ made: [DailyResult], stopped: Bool) {
        timer?.invalidate()
        timer = nil
        maker = nil
        runningID = nil
        eta = nil
        results[id] = made
        func count(_ o: DailyResult.Outcome) -> Int { made.filter { $0.outcome == o }.count }
        let good = count(.made), raw = count(.native), bad = count(.failed) + count(.unreadable)
        var parts = ["\(Fmt.count(good)) dail\(good == 1 ? "y" : "ies") made"]
        if raw > 0 { parts.append("\(Fmt.count(raw)) camera raw skipped") }
        if bad > 0 { parts.append("\(Fmt.count(bad)) couldn't be made") }
        let state: QueueJob.State
        let summary: String
        if stopped {
            state = .stopped
            summary = "Stopped, " + parts[0]
        } else if made.isEmpty {
            state = .done
            summary = "No video clips found"
        } else {
            state = bad > 0 ? .attention : .done
            summary = parts.joined(separator: ", ")
        }
        queue?.externalFinished(id, state: state, summary: summary)
    }
}

extension TransferModel {
    /// Picks folders (or clips) and lines up dailies for them with the settings in the Dailies pane.
    func chooseDailiesFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Make Dailies"
        panel.message = "Choose folders of clips. Each daily is an H.264 file with the look and burn-ins, saved in the dailies folder."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        enqueueDailies(roots: panel.urls.map { $0.standardizedFileURL.path })
    }

    /// Dailies for clips already on a drive, with the form's settings.
    func enqueueDailies(roots: [String]) {
        guard !roots.isEmpty else { return }
        let names = roots.map { ($0 as NSString).lastPathComponent }
        enqueueDailies(roots: roots, settings: dailies,
                       title: names.count == 1 ? "Dailies for \(names[0])" : "Dailies for \(names.count) folders")
    }

    /// Asks for a folder to save dailies in. Returns the path, or nil when cancelled.
    static func chooseDailiesBase(current: String) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Dailies Here"
        panel.message = "Choose where dailies go. A folder your Google Drive, Dropbox or OneDrive app syncs uploads them for you."
        panel.directoryURL = URL(fileURLWithPath: current)
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return url.standardizedFileURL.path
    }
}
