import SwiftUI
import AppKit

// Proxy jobs in the shared queue. They run like Integrity and Duplicates ("external" jobs): the queue decides
// when one starts (it waits while another job is using the same drive), this runs it and reports back.

extension ProxySettings {
    private static let defaultsKey = "copyProxies"

    /// The choices last used in the copy form.
    static func saved() -> ProxySettings {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let s = try? JSONDecoder().decode(ProxySettings.self, from: data) else { return ProxySettings() }
        return s
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.defaultsKey) }
    }

    var summary: String { "\(codec.title), \(size.title.lowercased())" }
}

/// Runs one proxy job at a time for the queue and keeps what each job made.
@MainActor
final class ProxyJobs: ObservableObject {
    static let shared = ProxyJobs()

    @Published private(set) var runningID: UUID?
    @Published private(set) var progress = ProxyMaker.Progress()
    @Published private(set) var eta: String?
    @Published private(set) var results: [UUID: [ProxyResult]] = [:]

    weak var queue: TransferModel?
    private var maker: ProxyMaker?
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
        let maker = ProxyMaker(settings: job.options.proxies)
        self.maker = maker
        runningID = id
        progress = ProxyMaker.Progress()
        eta = nil
        workStarted = nil
        results[id] = []
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // Normal priority: macOS slows down work marked as background (utility) when anything else is busy.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let clips = ProxyMaker.clips(under: roots, keepGoing: { !maker.isCancelled }, found: { _ in })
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

    private func finished(_ id: UUID, _ made: [ProxyResult], stopped: Bool) {
        timer?.invalidate()
        timer = nil
        maker = nil
        runningID = nil
        eta = nil
        results[id] = made
        func count(_ o: ProxyResult.Outcome) -> Int { made.filter { $0.outcome == o }.count }
        let good = count(.made), had = count(.alreadyHad), bad = count(.failed) + count(.unreadable)
        var parts = ["\(Fmt.count(good)) prox\(good == 1 ? "y" : "ies") made"]
        if had > 0 { parts.append("\(Fmt.count(had)) already had one") }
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
    /// Picks folders (or clips) and lines up proxies for them, using the size and codec chosen in the copy form.
    func chooseProxyFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Make Proxies"
        panel.message = "Choose folders of clips. Each proxy goes in a Proxy folder beside its clip, where Resolve looks for it."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let roots = panel.urls.map { $0.standardizedFileURL.path }
        let names = roots.map { ($0 as NSString).lastPathComponent }
        enqueueProxies(roots: roots, settings: proxies,
                       title: names.count == 1 ? "Proxies for \(names[0])" : "Proxies for \(names.count) folders")
    }

    /// After a verified copy: proxies for what landed on the first destination, when the copy asked for them.
    func proxiesAfterCopy(_ id: UUID) {
        guard let job = queue.first(where: { $0.id == id }), job.kind == .copy,
              job.options.proxies.enabled, let dest = job.dests.first else { return }
        // The engine lays a source "A" out as "<destination>/A/…" (a single file as "<destination>/A").
        let roots = job.sources.map { TransferEngine.join(dest.path, $0.name) }
            .filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else { return }
        let names = job.sources.map(\.name)
        enqueueProxies(roots: roots, settings: job.options.proxies,
                       title: names.count == 1 ? "Proxies for \(names[0])" : "Proxies for \(names.count) items")
    }
}
