import SwiftUI
import AppKit

/// Rough time left for a job that knows how far along it is.
enum ETA {
    /// nil until there is enough to go on (a few seconds and a couple of percent).
    static func seconds(started: Date?, fraction: Double) -> TimeInterval? {
        guard let started, fraction > 0.015, fraction < 1 else { return nil }
        let elapsed = Date().timeIntervalSince(started)
        guard elapsed > 4 else { return nil }
        return elapsed * (1 - fraction) / fraction
    }

    static func text(_ seconds: TimeInterval?) -> String? {
        guard let s = seconds, s.isFinite, s >= 0 else { return nil }
        if s < 50 { return "under a minute left" }
        if s < 3600 { return "about \(Int((s / 60).rounded())) min left" }
        let h = Int(s / 3600), m = Int((s.truncatingRemainder(dividingBy: 3600)) / 60)
        return m == 0 ? "about \(h) hr left" : "about \(h) hr \(m) min left"
    }

    static func text(started: Date?, fraction: Double) -> String? {
        text(seconds(started: started, fraction: fraction))
    }
}

/// One copy or check lined up in the queue.
struct QueueJob: Identifiable {
    enum Kind { case copy, check, integrity, duplicates, proxies, photos, dailies }
    enum State { case waiting, running, done, attention, stopped }

    let id = UUID()
    var kind: Kind
    var title: String
    var detail: String
    var state: State = .waiting
    var fraction: Double = 0
    var summary = ""
    var bytes: Int64 = 0                 // size of the work when known (0 = not known yet)
    var counted = true                   // part of the queue run in progress
    var options = TransferOptions()
    var devices: Set<String> = []        // the drives and links it uses; jobs that share none can run together
    var after: UUID?                     // waits for this job to finish first (proxies wait for their copy)
    var startedAt: Date?                 // when it started running (for the queue's time left)
    var tries = 1                        // 2 and up: a retry of a job that didn't finish cleanly

    // Copy
    var sources: [TransferModel.SourceItem] = []
    var dests: [TransferModel.DestItem] = []
    var destNames: [String] = []
    var plan: TransferPlan?              // already listed (reused if recent)
    var planAt: Date?
    var result: TransferSnapshot?

    // Check a copy
    var original = ""
    var copy = ""
    var full = false
    var checkResult: CompareResult?

    // Integrity, duplicates and proxies (run outside JobRun, scheduled here). Proxies use `roots` and `options.proxies`.
    var roots: [String] = []
    var backups: [String] = []
    var decode = false
    var minSize: Int64 = 0
    var dailies = DailiesSettings()     // dailies jobs: look, burn-ins and the resolved output folder
    var isExternal: Bool { kind == .integrity || kind == .duplicates || kind == .proxies || kind == .photos || kind == .dailies }
    /// Proxies, JPEGs and dailies: they read the copy on the destination, not the card.
    var isRender: Bool { kind == .proxies || kind == .photos || kind == .dailies }

    var isFinished: Bool { state == .done || state == .attention || state == .stopped }
}

/// The Dock icon with a progress bar along the bottom while the queue runs.
@MainActor
enum DockProgress {
    private final class Tile: NSView {
        var fraction: Double = 0
        override func draw(_ dirtyRect: NSRect) {
            NSApp.applicationIconImage.draw(in: bounds)
            let w = bounds.width, h = bounds.height
            let track = NSRect(x: w * 0.10, y: h * 0.07, width: w * 0.80, height: h * 0.105)
            let radius = track.height / 2
            NSColor.black.withAlphaComponent(0.78).setFill()
            NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
            NSColor.white.withAlphaComponent(0.35).setStroke()
            let outline = NSBezierPath(roundedRect: track.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
            outline.lineWidth = 1
            outline.stroke()
            let inner = track.insetBy(dx: h * 0.018, dy: h * 0.018)
            let f = CGFloat(min(1, max(0, fraction)))
            let fill = NSRect(x: inner.minX, y: inner.minY, width: max(inner.height, inner.width * f), height: inner.height)
            NSColor(calibratedRed: 0.30, green: 0.85, blue: 1.0, alpha: 1).setFill()
            NSBezierPath(roundedRect: fill, xRadius: inner.height / 2, yRadius: inner.height / 2).fill()
        }
    }

    private static var tile: Tile?
    private static var shown: Int = -1
    private static var sources: [String: Double] = [:]

    /// Progress for one kind of work ("copy", "integrity"); nil when it stops. While several run,
    /// the bar shows their average.
    static func set(_ fraction: Double?, for source: String) {
        sources[source] = fraction.map { min(1, max(0, $0)) }
        show(sources.isEmpty ? nil : sources.values.reduce(0, +) / Double(sources.count))
    }

    /// nil removes the bar.
    private static func show(_ fraction: Double?) {
        let dock = NSApp.dockTile
        guard let fraction else {
            if tile != nil {
                tile = nil
                shown = -1
                dock.contentView = nil
                dock.display()
            }
            return
        }
        let step = Int((min(1, max(0, fraction)) * 200).rounded())
        if tile == nil {
            let t = Tile(frame: NSRect(origin: .zero, size: dock.size))
            tile = t
            dock.contentView = t
        } else if step == shown {
            return
        }
        shown = step
        tile?.fraction = fraction
        dock.display()
    }
}

/// One job while it runs: its engine, its timer and everything its live view shows.
@MainActor
final class JobRun: ObservableObject {
    enum Stage { case preparing, running, done }

    let id: UUID
    let kind: QueueJob.Kind
    let full: Bool
    var onProgress: (@MainActor (Double, Int64) -> Void)?
    var onFinish: (@MainActor (QueueJob.State, String, Double, TransferSnapshot?, CompareResult?) -> Void)?

    // Copy
    @Published private(set) var stage: Stage = .preparing
    @Published private(set) var snap = TransferSnapshot()
    @Published private(set) var speed: Double = 0          // bytes per second, smoothed
    @Published private(set) var history: [Double] = []     // one sample each half second (MB/s, or files/s while listing)
    @Published private(set) var graph: [Double] = []       // the whole job so far, thinned as it grows
    @Published private(set) var etaText: String?
    @Published private(set) var paceNote: String?
    @Published private(set) var destNames: [String] = []
    @Published private(set) var destSpeeds: [Double] = []   // bytes per second written, per destination
    @Published private(set) var listedFiles = 0            // found so far while a copy is being listed
    @Published private(set) var runOptions = TransferOptions()
    @Published private(set) var reportNote: String?        // set while the offload report is being written

    // Check a copy
    @Published private(set) var checkFraction: Double = 0
    @Published private(set) var checkStatus = "Listing both folders"
    @Published private(set) var checkETA: String?
    @Published private(set) var checkHashing = false
    @Published private(set) var checkListed = 0
    @Published private(set) var checkRate: Double = 0      // files per second while listing
    @Published private(set) var checkBytesDone: Int64 = 0
    @Published private(set) var checkBytesTotal: Int64 = 0
    @Published private(set) var checkFilesDone = 0
    @Published private(set) var checkFilesTotal = 0
    @Published private(set) var checkExpected = 0          // files a saved map says to expect (0 = no map)
    let startedAt = Date()

    private var runSources: [TransferModel.SourceItem] = []
    private var runDests: [TransferModel.DestItem] = []
    var destPaths: [String] { runDests.map(\.path) }
    private var lastDestCopied: [Int64] = []
    private var listCounter = Shared(0)
    private var prepStop = Shared(false)
    private var engine: TransferEngine?
    private var compare: CompareJob?
    private var timer: Timer?
    private var lastBytes: Int64 = 0
    private var lastTick = Date()
    private var lastListed = 0
    private var graphStride = 1          // half-second samples per graph point
    private var graphSum = 0.0
    private var graphCount = 0
    private var window: [(read: UInt64, write: [UInt64], copied: Int64, files: Int)] = []
    private var expected: [String: DeviceClass] = [:]     // path → what its drive should manage

    init(job: QueueJob, expectedCount: Int) {
        id = job.id
        kind = job.kind
        full = job.full
        checkExpected = expectedCount
    }

    var isPaused: Bool { snap.paused }
    var canPause: Bool { kind == .copy }
    /// Time left for this job, whichever kind it is.
    var eta: String? { kind == .copy ? etaText : checkETA }
    var fraction: Double { kind == .copy ? snap.fraction : checkFraction }
    /// Bytes per second right now (0 while listing).
    var liveSpeed: Double { kind == .check && !checkHashing ? 0 : speed }

    func start(_ job: QueueJob) {
        switch job.kind {
        case .copy: run(copy: job)
        case .check: run(check: job)
        case .integrity, .duplicates, .proxies, .photos, .dailies: break   // run by their own screens (ProxyJobs, PhotoJobs, DailiesJobs)
        }
    }

    func pause() { engine?.pause(); snap.paused = true }
    func resume() { engine?.resume(); snap.paused = false }
    func stop() { prepStop.value = true; engine?.cancel(); compare?.cancel() }

    private func startTimer() {
        timer?.invalidate()
        lastTick = Date()
        lastBytes = 0
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        if kind == .check { tickCheck() } else { tickCopy() }
    }

    /// Adds a sample to the whole-job graph. When it gets long, neighbours are averaged together
    /// so the full run always fits.
    private func plot(_ value: Double) {
        graphSum += value
        graphCount += 1
        guard graphCount >= graphStride else { return }
        graph.append(graphSum / Double(graphCount))
        graphSum = 0
        graphCount = 0
        if graph.count >= 480 {
            var half: [Double] = []
            half.reserveCapacity(240)
            var i = 0
            while i + 1 < graph.count {
                half.append((graph[i] + graph[i + 1]) / 2)
                i += 2
            }
            graph = half
            graphStride *= 2
        }
    }

    private func resetGraph() {
        graph = []
        graphStride = 1
        graphSum = 0
        graphCount = 0
    }

    // MARK: copy

    private func run(copy job: QueueJob) {
        let o = job.options
        let srcs = job.sources.map(\.path)
        let dests = job.dests.map(\.path)
        runSources = job.sources
        runDests = job.dests
        runOptions = o
        destNames = job.destNames
        stage = .preparing
        let counter = listCounter
        let stopFlag = prepStop
        startTimer()
        // A listing less than ten minutes old is still good; older than that, look again.
        var ready: TransferPlan?
        if let plan = job.plan, let at = job.planAt, Date().timeIntervalSince(at) < 600 { ready = plan }
        let prepared = ready
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let plan = prepared ?? TransferPlanner.build(sources: srcs, options: o, keepGoing: { !stopFlag.value },
                                                         found: { n in counter.value = n })
            var classes: [String: DeviceClass] = [:]
            for p in srcs + dests { if let c = Hardware.expected(forPath: p) { classes[p] = c } }
            let engine = TransferEngine(plan: plan, destinations: dests, options: o)
            if stopFlag.value { engine.cancel() }
            Task { @MainActor in self?.begin(engine, classes) }
            engine.run()
            Task { @MainActor in self?.finished(engine) }
        }
    }

    private func begin(_ engine: TransferEngine, _ classes: [String: DeviceClass]) {
        self.engine = engine
        expected = classes
        stage = .running
        lastBytes = 0
        lastTick = Date()
    }

    private func tickCopy() {
        guard let engine else {
            listedFiles = listCounter.value
            return
        }
        let s = engine.snapshot()
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        let moved = s.copiedBytes + s.verifiedBytes
        if dt > 0.2 {
            let instant = s.paused ? 0 : Double(moved - lastBytes) / dt
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            history.append(instant / 1_000_000)
            if history.count > 240 { history.removeFirst(history.count - 240) }
            if !s.paused { plot(instant / 1_000_000) }
            if lastDestCopied.count != s.destCopied.count { lastDestCopied = Array(repeating: 0, count: s.destCopied.count) }
            destSpeeds = s.destCopied.enumerated().map { i, c in
                s.paused ? 0 : max(0, Double(c - lastDestCopied[i]) / dt)
            }
            lastDestCopied = s.destCopied
            lastBytes = moved
            lastTick = now
            let left = Double((s.totalBytes + s.verifyTotal) - moved)
            let recent = history.suffix(20)
            let avg = recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count) * 1_000_000
            etaText = (avg > 0 && !s.paused && history.count >= 6) ? ETA.text(left / avg) : nil
            updatePace(s)
            snap = s
            onProgress?(s.fraction, s.totalBytes + s.verifyTotal)
        } else {
            snap = s
        }
    }

    /// Looks at the last ~20 seconds: which stage took the time, and is it under what that drive should do?
    private func updatePace(_ s: TransferSnapshot) {
        window.append((s.readNanos, s.writeNanos, s.copiedBytes, s.filesDone))
        if window.count > 40 { window.removeFirst(window.count - 40) }
        guard window.count >= 30, let first = window.first, !s.paused else { paceNote = nil; return }
        let bytes = Double(s.copiedBytes - first.copied)
        let files = max(1, s.filesDone - first.files)
        guard bytes > 50_000_000 else { paceNote = nil; return }
        let avgFile = Int64(bytes) / Int64(files)

        let readSecs = Double(s.readNanos - first.read) / 1e9
        var slowest: (name: String, verb: String, secs: Double, cls: DeviceClass?) =
            (runSources.first?.name ?? "The source", "reading", readSecs, runSources.first.flatMap { expected[$0.path] })
        for (i, d) in runDests.enumerated() where i < s.writeNanos.count && i < first.write.count {
            let secs = Double(s.writeNanos[i] - first.write[i]) / 1e9
            if secs > slowest.secs {
                slowest = (d.volumeName.isEmpty ? d.name : d.volumeName, "writing", secs, expected[d.path])
            }
        }
        guard slowest.secs > 1 else { paceNote = nil; return }
        paceNote = Pace.transferNote(name: slowest.name, verb: slowest.verb, mbps: bytes / slowest.secs / 1_000_000,
                                     expected: slowest.cls, averageFileBytes: avgFile)
    }

    private func finished(_ engine: TransferEngine) {
        timer?.invalidate()
        timer = nil
        let s = engine.snapshot()
        snap = s
        speed = 0
        etaText = nil
        paceNote = nil
        self.engine = nil
        stage = .done
        let state: QueueJob.State
        let summary: String
        if s.phase == .stopped {
            state = .stopped
            summary = "Stopped at \(Fmt.pct(s.fraction))"
        } else if s.problems.isEmpty {
            state = .done
            summary = runOptions.verify == .off ? "\(Fmt.count(s.good)) files copied" : "\(Fmt.count(s.good)) files verified"
        } else {
            state = .attention
            summary = "\(Fmt.count(s.problems.count)) need attention"
        }
        // Card memory: remember which card files this job verified on every destination.
        CardLedger.shared.recordFinished(engine: engine, dests: runDests, options: runOptions, stopped: s.phase == .stopped)
        if runOptions.report && s.phase != .stopped && !runDests.isEmpty {
            // The job stays in the queue as running (holding its drives) until the report is written.
            reportNote = "Writing the offload report…"
            let input = OffloadReport.Input(sources: runSources.map(\.path), destinations: runDests.map(\.path),
                                            destNames: destNames, options: runOptions, snapshot: s,
                                            rows: engine.manifestRows)
            let stopFlag = prepStop
            let done = summary
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let paths = OffloadReport.make(input, keepGoing: { !stopFlag.value })
                Task { @MainActor in self?.reportFinished(paths, s, state, done) }
            }
            return
        }
        onFinish?(state, summary, s.phase == .stopped ? s.fraction : 1, s, nil)
    }

    private func reportFinished(_ paths: [String], _ s: TransferSnapshot, _ state: QueueJob.State, _ summary: String) {
        var s = s
        s.reportPaths = paths
        snap = s
        reportNote = nil
        onFinish?(state, paths.isEmpty ? summary : summary + ", report saved", 1, s, nil)
    }

    // MARK: check a copy

    private func run(check job: QueueJob) {
        let cmp = CompareJob()
        compare = cmp
        stage = .running
        startTimer()
        let a = job.original, b = job.copy, full = job.full, o = job.options
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = cmp.run(original: a, copy: b, full: full, options: o)
            let cancelled = cmp.isCancelled
            Task { @MainActor in self?.checkFinished(result, cancelled: cancelled) }
        }
    }

    private func tickCheck() {
        guard let cmp = compare else { return }
        let p = cmp.progress
        let now = Date()
        let dt = now.timeIntervalSince(lastTick)
        guard dt > 0.2 else { return }
        lastTick = now
        if !p.hashing {
            // Listing: files found per second, and time left when a saved map says how many to expect.
            let rate = max(0, Double(p.listed - lastListed) / dt)
            lastListed = p.listed
            checkRate = checkRate == 0 ? rate : checkRate * 0.7 + rate * 0.3
            history.append(rate)
            plot(rate)
            checkListed = p.listed
            var listFraction = 0.0
            if checkExpected > 0 { listFraction = min(0.99, Double(p.listed) / Double(checkExpected)) }
            checkFraction = full ? 0 : listFraction
            checkStatus = "Listing both folders"
            checkETA = checkExpected > 0 ? ETA.text(started: startedAt, fraction: listFraction) : nil
        } else {
            if !checkHashing {
                // The checksum pass starts: a fresh graph, in MB/s.
                checkHashing = true
                history = []
                resetGraph()
                lastBytes = 0
                speed = 0
            }
            let instant = max(0, Double(p.bytesDone - lastBytes) / dt)
            lastBytes = p.bytesDone
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            history.append(instant / 1_000_000)
            plot(instant / 1_000_000)
            checkFraction = p.fraction
            checkStatus = "Comparing checksums"
            checkListed = p.listed
            checkBytesDone = p.bytesDone
            checkBytesTotal = p.bytesTotal
            checkFilesDone = p.filesDone
            checkFilesTotal = p.filesTotal
            let recent = history.suffix(20)
            let avg = recent.isEmpty ? 0 : recent.reduce(0, +) / Double(recent.count) * 1_000_000
            checkETA = (avg > 0 && history.count >= 6) ? ETA.text(Double(p.bytesTotal - p.bytesDone) / avg) : nil
        }
        if history.count > 240 { history.removeFirst(history.count - 240) }
        onProgress?(checkFraction, p.bytesTotal)
    }

    private func checkFinished(_ result: CompareResult, cancelled: Bool) {
        timer?.invalidate()
        timer = nil
        compare = nil
        checkETA = nil
        speed = 0
        stage = .done
        if cancelled {
            onFinish?(.stopped, "Stopped", checkFraction, nil, nil)
            return
        }
        let summary: String
        if result.isComplete {
            summary = full ? "Complete, \(Fmt.count(result.matched)) checksums match" : "Complete, \(Fmt.count(result.matched)) files"
        } else {
            summary = "\(Fmt.count(result.missing.count)) missing from the copy, \(Fmt.count(result.different.count)) different"
        }
        onFinish?(result.isComplete ? .done : .attention, summary, 1, nil, result)
    }
}

/// State for the Copy & Verify screen: what to copy, where, how, and the queue of jobs.
@MainActor
final class TransferModel: ObservableObject {
    struct SourceItem: Identifiable, Equatable {
        let path: String
        var files = 0
        var bytes: Int64 = 0
        var sized = false
        var isFolder = false
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
    }

    struct DestItem: Identifiable, Equatable {
        let path: String
        var volumeName = ""
        var free: Int64 = 0
        var total: Int64 = 0
        var id: String { path }
        var name: String { (path as NSString).lastPathComponent }
    }

    /// Jobs run together, up to this many: on separate drives, or sharing an SSD that has bandwidth to spare.
    static let maxTogether = 4
    /// Share of an SSD's usual rate the jobs on it may add up to before the next one waits.
    static let shareHeadroom = 0.85
    /// What each drive in the queue can sustain (bytes/s) and whether jobs may share it. nil: unknown, never shared.
    private var driveCaps: [String: (rate: Double, shareable: Bool)?] = [:]
    private var lastAdvance = Date.distantPast
    /// "NINJAV" for a waiting job held up by that drive (shown in its row).
    @Published private(set) var waitReason: [UUID: String] = [:]
    private var driveNames: [String: String] = [:]

    /// Work another screen runs (Integrity, Duplicates) but this queue schedules.
    struct Runner {
        var start: @MainActor (QueueJob) -> Void
        var stop: @MainActor () -> Void
        var pause: (@MainActor () -> Void)?
        var resume: (@MainActor () -> Void)?
    }
    struct ExternalState {
        var line = ""
        var speed: Double = 0
        var eta: String?
        var paused = false
    }
    var runners: [QueueJob.Kind: Runner] = [:]
    @Published private(set) var external: [UUID: ExternalState] = [:]

    @Published var mode = 0                               // the new-job form: 0 copy, 1 check a copy
    @Published var showQueue = true                       // the queue column
    /// Proxies, JPEGs and dailies wait behind the copies, so every card is offloaded first.
    @Published var rendersLast: Bool = UserDefaults.standard.object(forKey: "queueRendersLast") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(rendersLast, forKey: "queueRendersLast")
            if rendersLast { sortRendersLast(); advance() }
        }
    }
    /// Eject each drive once the last job in the queue that uses it is done.
    @Published var ejectWhenDone: Bool = UserDefaults.standard.bool(forKey: "queueEjectWhenDone") {
        didSet { UserDefaults.standard.set(ejectWhenDone, forKey: "queueEjectWhenDone") }
    }
    /// Copies that didn't finish cleanly are tried once more on their own (when the files can be found).
    @Published var autoRetry: Bool = UserDefaults.standard.object(forKey: "queueAutoRetry") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoRetry, forKey: "queueAutoRetry") }
    }
    /// Copies waiting for their card to come back before the automatic retry.
    private var retryWhenMounted = Set<UUID>()
    private var mountObserver: NSObjectProtocol?
    /// Open folders on the drives the queue still needs, so Finder can't eject one mid-job.
    private var holds: [String: Int32] = [:]
    /// Drives used in this queue run: their volumes, and whether every job on them ended done.
    private var driveUse: [String: (volumes: Set<String>, clean: Bool, names: [String])] = [:]

    // Copy: setup (the next job being put together; editable while others run)
    @Published private(set) var sources: [SourceItem] = []
    @Published private(set) var destinations: [DestItem] = []
    @Published var hash: HashKind = HashKind(rawValue: UserDefaults.standard.string(forKey: "copyHash") ?? "") ?? .xxh64 {
        didSet { UserDefaults.standard.set(hash.rawValue, forKey: "copyHash") }
    }
    @Published var verify: VerifyMode = VerifyMode(rawValue: UserDefaults.standard.string(forKey: "copyVerify") ?? "") ?? .destination {
        didSet { UserDefaults.standard.set(verify.rawValue, forKey: "copyVerify") }
    }
    @Published var conflict: ConflictPolicy = .skip        // always starts on the safe choice
    @Published var includeHidden = true
    @Published var writeLists = true
    @Published var proxies: ProxySettings = .saved() { didSet { proxies.save() } }   // Resolve proxies after the copy
    @Published var photos: PhotoSettings = .saved() { didSet { photos.save() } }     // JPEGs from raw photos (RawPhotos.swift)
    @Published var dailies: DailiesSettings = .saved() { didSet { dailies.save() } } // review copies (Dailies.swift)
    @Published var report: Bool = UserDefaults.standard.bool(forKey: "copyReport") {
        didSet { UserDefaults.standard.set(report, forKey: "copyReport") }
    }
    @Published var namePrefix = ""                         // like `conflict`, starts empty for every job

    // Check a copy: setup
    @Published var original: String?
    @Published var copyFolder: String?
    @Published var checkFull = false

    // Queue
    @Published private(set) var queue: [QueueJob] = []
    @Published private(set) var runs: [UUID: JobRun] = [:]   // the jobs running now
    @Published var inspectID: UUID?                        // the job shown in full; nil shows the new-job form
    @Published private(set) var queueETA: String?
    /// The whole queue run's speed (MB/s), one sample a second, thinned as it grows (the Queue screen's graph).
    @Published private(set) var queueGraph: [Double] = []
    private var lastGraphSample = Date.distantPast
    var queueStartedAt: Date? { queueStarted }
    private var lastFinishedID: UUID?
    private var queueStarted: Date?

    /// How many files a folder held when it was last mapped, if a saved map covers it.
    var expectedFiles: (@MainActor (String) -> Int?)?
    /// Called when a copy or copy check ends (offload presets eject verified cards).
    var onJobFinished: (@MainActor (QueueJob) -> Void)?

    private(set) var plans: [String: (plan: TransferPlan, at: Date, hidden: Bool)] = [:]

    var isBusy: Bool { !runs.isEmpty || !external.isEmpty }
    /// A copy or copy check is running (Integrity and Duplicates have their own rail items).
    var copyBusy: Bool { !runs.isEmpty }
    var busyFraction: Double { queueFraction }

    // MARK: queue

    var waitingCount: Int { queue.filter { $0.state == .waiting }.count }
    var runningCount: Int { runs.count + external.count }
    var countedJobs: [QueueJob] { queue.filter { $0.counted } }
    /// Bytes per second across every running job.
    var totalSpeed: Double { runs.values.reduce(0) { $0 + $1.liveSpeed } + external.values.reduce(0) { $0 + $1.speed } }
    var lastFinishedJob: QueueJob? {
        guard let id = lastFinishedID else { return nil }
        return queue.first { $0.id == id }
    }

    /// Progress through every job in this run, weighted by size where the sizes are known.
    var queueFraction: Double {
        let jobs = countedJobs
        guard !jobs.isEmpty else { return 0 }
        let known = jobs.filter { $0.bytes > 0 }.map { Double($0.bytes) }
        let typical = known.isEmpty ? 1 : known.reduce(0, +) / Double(known.count)
        var total = 0.0, done = 0.0
        for j in jobs {
            let w = j.bytes > 0 ? Double(j.bytes) : typical
            total += w
            switch j.state {
            case .waiting: break
            case .running: done += w * min(1, max(0, j.fraction))
            case .done, .attention, .stopped: done += w
            }
        }
        return total > 0 ? min(1, done / total) : 0
    }

    /// The job shown in full beside the queue, if one is picked.
    var shownJob: QueueJob? {
        guard let id = inspectID else { return nil }
        return queue.first { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout QueueJob) -> Void) {
        guard let i = queue.firstIndex(where: { $0.id == id }) else { return }
        change(&queue[i])
    }

    private func devices(for job: QueueJob) -> Set<String> {
        var paths = job.sources.map(\.path) + job.dests.map(\.path)
        if job.kind == .check { paths += [job.original, job.copy] }
        // A duplicate search mostly reads Stowmap's own maps, with small reads here and there,
        // so it doesn't hold any drive. An integrity check reads its folders end to end.
        if job.kind == .integrity || job.kind == .proxies || job.kind == .photos || job.kind == .dailies { paths += job.roots }
        var keys = Set<String>()
        for path in paths {
            let key = Hardware.deviceKey(forPath: path)
            keys.insert(key)
            if driveNames[key] == nil {
                driveNames[key] = key == "network" ? "the network" : OffloadAutomation.driveName(path)
            }
            if driveCaps[key] == nil {
                driveCaps[key] = .some(Hardware.expected(forPath: path).map { (rate: $0.mbps * 1_000_000, shareable: $0.shareable && key.hasPrefix("disk:")) })
            }
        }
        return keys
    }

    /// Bytes per second a job pushes through each of its drives: measured once it runs, otherwise
    /// estimated from the slowest drive it uses (it can't go faster than that).
    private func measured(_ job: QueueJob) -> Bool {
        guard job.state == .running else { return false }
        let live = runs[job.id]?.liveSpeed ?? external[job.id]?.speed ?? 0
        let elapsed = job.startedAt.map { Date().timeIntervalSince($0) } ?? 0
        return live > 0 && elapsed > 8
    }

    /// What a job counts for on one drive. A guess (not yet measured) counts for at most a quarter of a shared SSD:
    /// card readers report themselves like SSDs, so the guess is often far above what a card really reads.
    private func load(of job: QueueJob, on d: String) -> Double {
        let need = demand(of: job)
        if measured(job) { return need }
        guard let cap = driveCaps[d] ?? nil, cap.shareable else { return need.isFinite ? need : .greatestFiniteMagnitude / 8 }
        return min(need.isFinite ? need : cap.rate, cap.rate * 0.25)
    }

    private func demand(of job: QueueJob) -> Double {
        if job.state == .running {
            let live = runs[job.id]?.liveSpeed ?? external[job.id]?.speed ?? 0
            let elapsed = job.startedAt.map { Date().timeIntervalSince($0) } ?? 0
            if live > 0 && elapsed > 8 { return live * 1.15 }
        }
        let rates = job.devices.compactMap { driveCaps[$0] ?? nil }.map(\.rate)
        let slowest = rates.min() ?? .infinity
        // Renders are held back by decoding and encoding more than by the drive.
        if job.isRender { return min(slowest, 250_000_000) }
        return slowest
    }

    /// The drives that stop a waiting job from starting now (empty: it can start).
    private func blockers(for job: QueueJob, load: [String: Double]) -> Set<String> {
        var out = Set<String>()
        for d in job.devices {
            guard let used = load[d] else { continue }
            guard let cap = driveCaps[d] ?? nil, cap.shareable,
                  used + self.load(of: job, on: d) <= cap.rate * Self.shareHeadroom else { out.insert(d); continue }
        }
        return out
    }

    private func enqueue(_ job: QueueJob, at slot: Int? = nil) {
        var job = job
        job.devices = devices(for: job)
        let wasIdle = !isBusy
        if wasIdle {
            // A new run: jobs finished earlier no longer count toward its progress.
            for i in queue.indices { queue[i].counted = false }
            inspectID = nil
        }
        if let slot {
            queue.insert(job, at: min(max(0, slot), queue.count))
        } else if rendersLast && !job.isRender && job.state == .waiting {
            // Before the run of waiting proxies/JPEGs/dailies at the end of the queue.
            var at = queue.count
            while at > 0, queue[at - 1].state == .waiting, queue[at - 1].isRender { at -= 1 }
            queue.insert(job, at: at)
        } else {
            queue.append(job)
        }
        showQueue = true
        if wasIdle && !job.isExternal { inspectID = job.id }
        advance()
        refreshHolds()
    }

    /// Starts every waiting job that fits: its drives are free, or they're SSDs with bandwidth to spare for it.
    /// A job never jumps ahead of an earlier waiting one on the drive that's holding that one up.
    private func advance() {
        lastAdvance = Date()
        var load: [String: Double] = [:]
        for j in queue where j.state == .running {
            for d in j.devices { load[d, default: 0] += self.load(of: j, on: d) }
        }
        var held = Set<String>()
        var active = runs.count + external.count
        // Integrity and Duplicates each show one job at a time, so a second waits for the first.
        var busyKinds = Set(queue.filter { $0.state == .running && $0.isExternal }.map(\.kind))
        var heldKinds = Set<QueueJob.Kind>()
        for i in queue.indices where queue[i].state == .waiting {
            // Proxies wait in the queue for their copy; they hold nothing until it's done.
            if let a = queue[i].after, queue.contains(where: { $0.id == a && !$0.isFinished }) { continue }
            let d = queue[i].devices
            let kind = queue[i].kind
            let kindFree = !queue[i].isExternal || (!busyKinds.contains(kind) && !heldKinds.contains(kind))
            let blocked = blockers(for: queue[i], load: load)
            if active < Self.maxTogether && kindFree && blocked.isEmpty && d.isDisjoint(with: held) {
                for k in d { load[k, default: 0] += self.load(of: queue[i], on: k) }
                waitReason[queue[i].id] = nil
                active += 1
                if queue[i].isExternal { busyKinds.insert(kind) }
                start(i)
            } else {
                waitReason[queue[i].id] = blocked.isEmpty ? nil : TransferModel.listNames(blocked.map { driveNames[$0] ?? "a drive" }.sorted())
                // Hold only the drives that are short, so a later job on other drives (or on spare SSD bandwidth) still goes.
                held.formUnion(blocked)
                if queue[i].isExternal { heldKinds.insert(kind) }
            }
        }
        if !isBusy, queueStarted != nil {
            queueStarted = nil
            queueETA = nil
            DockProgress.set(nil, for: "copy")
            NSSound(named: "Glass")?.play()
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    private func start(_ i: Int) {
        if queueStarted == nil { queueStarted = Date(); queueGraph = [] }
        queue[i].state = .running
        queue[i].startedAt = Date()
        queue[i].counted = true
        let job = queue[i]
        let id = job.id
        if job.isExternal {
            guard let runner = runners[job.kind] else {
                queue[i].state = .stopped
                queue[i].summary = "Couldn't start"
                return
            }
            external[id] = ExternalState()
            DockProgress.set(queueFraction, for: "copy")
            runner.start(job)
            return
        }
        var want = 0
        if job.kind == .check, let a = expectedFiles?(job.original), let b = expectedFiles?(job.copy) { want = a + b }
        let run = JobRun(job: job, expectedCount: want)
        run.onProgress = { [weak self] fraction, bytes in
            guard let self else { return }
            self.update(id) { j in
                j.fraction = fraction
                if bytes > 0 { j.bytes = bytes }
            }
            self.refreshQueue()
        }
        run.onFinish = { [weak self] state, summary, fraction, snap, result in
            guard let self else { return }
            self.update(id) { j in
                j.state = state
                j.summary = summary
                j.fraction = fraction
                j.plan = nil
                j.result = snap
                j.checkResult = result
            }
            self.runs[id] = nil
            self.lastFinishedID = id
            self.refreshHolds()                  // let go of drives no other job needs, so a preset can eject its card
            if let done = self.queue.first(where: { $0.id == id }) { self.onJobFinished?(done) }
            self.refreshQueue()
            // Settle the jobs waiting on this copy first, so advance() never starts one the copy didn't earn.
            self.settleProxies(after: id, state: state)
            self.settlePhotos(after: id, state: state)
            self.settleDailies(after: id, state: state)
            self.advance()
            self.releaseDrives(of: id)
            self.scheduleAutoRetry(id)
        }
        runs[id] = run
        DockProgress.set(queueFraction, for: "copy")
        run.start(job)
    }

    private func refreshQueue() {
        guard queueStarted != nil else { return }
        // Measured speeds settle a few seconds in; a waiting job may now fit beside the running ones.
        if Date().timeIntervalSince(lastAdvance) > 5, queue.contains(where: { $0.state == .waiting }) { advance() }
        let f = queueFraction
        if Date().timeIntervalSince(lastGraphSample) >= 1 {
            lastGraphSample = Date()
            queueGraph.append(totalSpeed / 1_000_000)
            if queueGraph.count > 600 {
                let g = queueGraph
                var half: [Double] = []
                half.reserveCapacity(g.count / 2)
                var k = 0
                while k + 1 < g.count {
                    let pair: Double = g[k] + g[k + 1]
                    half.append(pair / 2)
                    k += 2
                }
                queueGraph = half
            }
        }
        DockProgress.set(f, for: "copy")
        queueETA = ETA.text(queueSecondsLeft())
    }

    /// Time until the whole queue is done. Each running job's own time left, then the waiting jobs laid out
    /// behind whatever holds their drives (jobs on separate drives run side by side). nil while any running
    /// job hasn't measured itself yet.
    func queueSecondsLeft() -> TimeInterval? {
        let now = Date()
        var rates: [QueueJob.Kind: [Double]] = [:]                 // bytes per second, by kind
        var busyUntil: [String: TimeInterval] = [:]                // drive → seconds from now
        var endOf: [UUID: TimeInterval] = [:]
        var total: TimeInterval = 0
        for j in queue where j.state == .running {
            guard let started = j.startedAt, let left = ETA.seconds(started: started, fraction: j.fraction) else { return nil }
            let elapsed = now.timeIntervalSince(started)
            if j.bytes > 0, elapsed > 0 { rates[j.kind, default: []].append(Double(j.bytes) * j.fraction / elapsed) }
            for d in j.devices { busyUntil[d] = max(busyUntil[d] ?? 0, left) }
            endOf[j.id] = left
            total = max(total, left)
        }
        let anyRates = rates.values.flatMap { $0 }
        let knownRunning = queue.filter { $0.state == .running }.compactMap { endOf[$0.id] }
        let typical = knownRunning.isEmpty ? nil : knownRunning.reduce(0, +) / Double(knownRunning.count)
        for j in queue where j.state == .waiting {
            var work: TimeInterval?
            if j.bytes > 0, let r = (rates[j.kind] ?? anyRates).max(), r > 0 { work = Double(j.bytes) / r }
            else if j.kind == .proxies || j.kind == .photos || j.kind == .dailies, let a = j.after, let copy = queue.first(where: { $0.id == a }), copy.bytes > 0,
                    let r = rates[.copy]?.max(), r > 0 {
                work = Double(copy.bytes) / 2 / r            // proxies of a card take about as long as reading it once
            }
            guard let w = work ?? typical else { return nil }
            // SSDs with bandwidth to spare are shared, so only the other drives make a job wait its turn.
            var start = j.devices.filter { !((driveCaps[$0] ?? nil)?.shareable ?? false) }.map { busyUntil[$0] ?? 0 }.max() ?? 0
            if let a = j.after, let e = endOf[a] { start = max(start, e) }
            let end = start + w
            for d in j.devices { busyUntil[d] = end }
            endOf[j.id] = end
            total = max(total, end)
        }
        return total > 0 ? total : nil
    }

    /// Progress from a job another screen is running.
    func externalProgress(_ id: UUID, fraction: Double, bytes: Int64, line: String, speed: Double, eta: String?, paused: Bool) {
        guard external[id] != nil else { return }
        external[id] = ExternalState(line: line, speed: speed, eta: eta, paused: paused)
        update(id) { j in
            j.fraction = fraction
            if bytes > 0 { j.bytes = bytes }
        }
        refreshQueue()
    }

    /// A job another screen was running has ended.
    func externalFinished(_ id: UUID, state: QueueJob.State, summary: String) {
        guard external[id] != nil else { return }
        external[id] = nil
        update(id) { j in
            j.state = state
            j.summary = summary
            j.fraction = state == .stopped ? j.fraction : 1
        }
        lastFinishedID = id
        refreshQueue()
        refreshHolds()
        advance()
        releaseDrives(of: id)
    }

    func waiting(_ kind: QueueJob.Kind) -> Int { queue.filter { $0.kind == kind && $0.state == .waiting }.count }

    private func runner(for id: UUID) -> Runner? {
        guard external[id] != nil, let job = queue.first(where: { $0.id == id }) else { return nil }
        return runners[job.kind]
    }

    func canPause(_ id: UUID) -> Bool { runs[id]?.canPause ?? (runner(for: id)?.pause != nil) }
    func isPaused(_ id: UUID) -> Bool { runs[id]?.isPaused ?? (external[id]?.paused ?? false) }

    /// Takes a job that hasn't started out of the queue, or clears a finished one from the list.
    func remove(_ id: UUID) {
        guard runs[id] == nil, external[id] == nil else { return }
        queue.removeAll { $0.id == id || ($0.after == id && $0.state == .waiting) }
        retryWhenMounted.remove(id)
        if inspectID == id { inspectID = nil }
        advance()
        refreshHolds()
    }

    /// Moves a waiting job up or down past the next waiting job (running and finished jobs stay put).
    func moveWaiting(_ id: UUID, up: Bool) {
        guard let i = queue.firstIndex(where: { $0.id == id }), queue[i].state == .waiting else { return }
        let others = up ? Array(queue.indices.prefix(i).reversed()) : Array(queue.indices.suffix(from: i + 1))
        guard let j = others.first(where: { queue[$0].state == .waiting }) else { return }
        queue.swapAt(i, j)
        advance()
    }

    /// Moves a waiting job ahead of every other waiting job.
    func moveWaitingToFront(_ id: UUID) {
        guard let i = queue.firstIndex(where: { $0.id == id }), queue[i].state == .waiting,
              let first = queue.firstIndex(where: { $0.state == .waiting }), first < i else { return }
        let job = queue.remove(at: i)
        queue.insert(job, at: first)
        advance()
    }

    /// Drag and drop: puts a waiting job just above another waiting job.
    func moveWaiting(_ id: UUID, before target: UUID) {
        guard id != target,
              let from = queue.firstIndex(where: { $0.id == id }), queue[from].state == .waiting,
              queue.contains(where: { $0.id == target && $0.state == .waiting }) else { return }
        let job = queue.remove(at: from)
        let t = queue.firstIndex(where: { $0.id == target }) ?? from
        queue.insert(job, at: t)
        advance()
    }

    /// Drag and drop onto the end of the queue.
    func moveWaitingToEnd(_ id: UUID) {
        guard let from = queue.firstIndex(where: { $0.id == id }), queue[from].state == .waiting else { return }
        queue.append(queue.remove(at: from))
        advance()
    }

    /// Moves every waiting proxies/JPEGs/dailies job behind the waiting copies and checks, keeping each group's order.
    func sortRendersLast() {
        let slots = queue.indices.filter { queue[$0].state == .waiting }
        let waiting = slots.map { queue[$0] }
        let sorted = waiting.filter { !$0.isRender } + waiting.filter(\.isRender)
        for (slot, job) in zip(slots, sorted) { queue[slot] = job }
    }

    var hasWaitingRenders: Bool { queue.contains { $0.state == .waiting && $0.isRender } }

    // MARK: eject when done

    private func paths(of job: QueueJob) -> [String] {
        var p = job.sources.map(\.path) + job.dests.map(\.path) + job.roots
        if job.kind == .check { p += [job.original, job.copy] }
        return p.filter { !$0.isEmpty }
    }

    /// After a job ends: notes the drives it used, and ejects each one no other unfinished job needs,
    /// when "eject when done" is on and every job that used it ended done.
    private func releaseDrives(of id: UUID) {
        refreshHolds()
        guard let job = queue.first(where: { $0.id == id }) else { return }
        let boot = Hardware.deviceKey(forPath: "/")
        for path in paths(of: job) {
            let key = Hardware.deviceKey(forPath: path)
            guard key.hasPrefix("disk:"), key != boot,
                  let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeURLKey, .volumeIsInternalKey, .volumeNameKey]),
                  let vol = rv.volume?.path, vol != "/", rv.volumeIsInternal != true else { continue }
            var use = driveUse[key] ?? (volumes: [], clean: true, names: [])
            use.volumes.insert(vol)
            if let n = rv.volumeName, !use.names.contains(n) { use.names.append(n) }
            driveUse[key] = use
        }
        for key in job.devices where driveUse[key] != nil {
            let open = queue.contains { !$0.isFinished && $0.devices.contains(key) }
            if job.state != .done { driveUse[key]?.clean = false }
            if open { continue }
            guard let use = driveUse.removeValue(forKey: key), ejectWhenDone else { continue }
            let name = TransferModel.listNames(use.names)
            guard use.clean else {
                OffloadNotifier.post("\(name) stays in: a job that used it needs attention or was stopped.")
                continue
            }
            for vol in use.volumes where FileManager.default.fileExists(atPath: vol) {
                FileManager.default.unmountVolume(at: URL(fileURLWithPath: vol), options: [.allPartitionsAndEjectDisk]) { error in
                    Task { @MainActor in
                        if error == nil {
                            OffloadNotifier.post("\(name) is done and ejected.")
                        } else {
                            // An offload preset may have ejected it a moment earlier; only speak up if it's still there.
                            try? await Task.sleep(nanoseconds: 1_500_000_000)
                            if FileManager.default.fileExists(atPath: vol) {
                                OffloadNotifier.post("\(name) is done but couldn't be ejected. Something may still be using it.")
                            }
                        }
                    }
                }
            }
        }
        if !isBusy && !queue.contains(where: { $0.state == .waiting }) { driveUse = [:] }
    }

    static func listNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return "The drive"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }

    func canMove(_ id: UUID, up: Bool) -> Bool {
        guard let i = queue.firstIndex(where: { $0.id == id }), queue[i].state == .waiting else { return false }
        let others = up ? Array(queue.indices.prefix(i)) : Array(queue.indices.suffix(from: i + 1))
        return others.contains { queue[$0].state == .waiting }
    }

    /// Takes a waiting copy out of the queue and puts it back in the form to change and start again.
    func editWaiting(_ id: UUID) {
        guard let job = queue.first(where: { $0.id == id }), job.state == .waiting, job.kind == .copy else { return }
        remove(id)
        sources = job.sources
        destinations = job.dests
        plans = [:]
        applyFormOptions(job.options)
        mode = 0
        inspectID = nil
    }

    func clearFinished() {
        queue.removeAll { $0.isFinished }
        inspectID = nil
    }

    func pause(_ id: UUID) { runs[id]?.pause(); runner(for: id)?.pause?() }
    func resume(_ id: UUID) { runs[id]?.resume(); runner(for: id)?.resume?() }
    /// Stops one running job. Jobs waiting for its drives start next.
    func stop(_ id: UUID) { runs[id]?.stop(); runner(for: id)?.stop() }

    /// Stops every running job and everything waiting.
    func stopQueue() {
        for i in queue.indices where queue[i].state == .waiting {
            queue[i].state = .stopped
            queue[i].summary = "Not started"
        }
        for run in runs.values { run.stop() }
        for id in external.keys { runner(for: id)?.stop() }
        retryWhenMounted.removeAll()
        refreshHolds()
    }

    // MARK: try again

    func canRetry(_ id: UUID) -> Bool {
        guard let j = queue.first(where: { $0.id == id }) else { return false }
        return (j.kind == .copy || j.kind == .check) && (j.state == .attention || j.state == .stopped)
    }

    /// Puts a copy (or copy check) that didn't finish cleanly back in the queue where it was. Files already on a
    /// destination are kept and checked against the source; only the rest are copied. A card that came back
    /// under another name ("NO NAME 1") is found again.
    @discardableResult
    func retry(_ id: UUID, automatic: Bool = false) -> Bool {
        guard canRetry(id), let i = queue.firstIndex(where: { $0.id == id }) else { return false }
        let old = queue[i]
        var job = QueueJob(kind: old.kind, title: old.title, detail: old.detail)
        job.options = old.options
        job.options.conflict = .skip
        job.tries = old.tries + 1
        job.dests = old.dests
        job.destNames = old.destNames
        job.bytes = old.bytes
        if old.kind == .copy {
            var sources: [SourceItem] = []
            for s in old.sources {
                guard let p = Self.locate(s.path, size: s.isFolder ? 0 : s.bytes) else { return false }
                var item = SourceItem(path: p, files: s.files, bytes: s.bytes, sized: s.sized, isFolder: s.isFolder)
                item.sized = s.sized
                sources.append(item)
            }
            job.sources = sources
            guard job.dests.allSatisfy({ OffloadAutomation.isFolder($0.path) }) else { return false }
        } else {
            guard let a = Self.locate(old.original, size: 0), let b = Self.locate(old.copy, size: 0) else { return false }
            job.original = a
            job.copy = b
            job.full = old.full
        }
        retryWhenMounted.remove(id)
        let hadDailies = queue.contains { $0.after == id && $0.kind == .dailies }
        // Take out the old row and the renders it skipped; the retry queues its own.
        queue.removeAll { $0.id == id || ($0.after == id && $0.isFinished) }
        if inspectID == id { inspectID = nil }
        enqueue(job, at: i)
        if job.kind == .copy {
            queueProxies(after: job)
            queuePhotos(after: job)
            if hadDailies { queueDailies(after: job) }
        }
        if automatic {
            OffloadNotifier.post("\(old.title) didn't finish cleanly, so Stowmap is trying it again.")
        }
        return true
    }

    /// The path, or the same file or folder on a card that came back under another name.
    nonisolated static func locate(_ path: String, size: Int64) -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return path }
        let parts = (path as NSString).pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        let rest = parts.count > 3 ? NSString.path(withComponents: Array(parts[3...])) : ""
        let vols = (try? fm.contentsOfDirectory(atPath: "/Volumes")) ?? []
        let hits = vols.compactMap { v -> String? in
            let candidate = rest.isEmpty ? "/Volumes/\(v)" : "/Volumes/\(v)/\(rest)"
            guard fm.fileExists(atPath: candidate) else { return nil }
            if size > 0, let a = try? fm.attributesOfItem(atPath: candidate), (a[.size] as? NSNumber)?.int64Value != size { return nil }
            return candidate
        }
        // Only when exactly one drive has it: two cards with the same folders must never be mixed up.
        return hits.count == 1 ? hits[0] : nil
    }

    /// After a copy ends with problems (not stopped by you): one automatic retry, now if its files are there,
    /// otherwise as soon as its card is plugged back in.
    private func scheduleAutoRetry(_ id: UUID) {
        guard autoRetry, let job = queue.first(where: { $0.id == id }), job.kind == .copy,
              job.state == .attention, job.tries < 2 else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, self.canRetry(id) else { return }
            if !self.retry(id, automatic: true) { self.waitForMount(id) }
        }
    }

    private func waitForMount(_ id: UUID) {
        retryWhenMounted.insert(id)
        guard mountObserver == nil else { return }
        mountObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification,
                                                                          object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)      // let the card finish mounting
                for id in self.retryWhenMounted where self.canRetry(id) {
                    if self.retry(id, automatic: true) { self.retryWhenMounted.remove(id) }
                }
                self.retryWhenMounted = self.retryWhenMounted.filter { self.canRetry($0) }
            }
        }
    }

    // MARK: keep drives in while they're needed

    /// Holds a folder open on every drive a waiting or running job uses (not this Mac's own disk), so Finder
    /// says the drive is in use instead of ejecting it mid-job. Lets go as soon as no job needs it.
    func refreshHolds() {
        var need = Set<String>()
        for j in queue where !j.isFinished {
            for p in paths(of: j) {
                guard let rv = try? URL(fileURLWithPath: p).resourceValues(forKeys: [.volumeURLKey, .volumeIsInternalKey, .volumeIsLocalKey]),
                      let vol = rv.volume?.path, vol != "/", rv.volumeIsInternal != true, rv.volumeIsLocal == true else { continue }
                need.insert(vol)
            }
        }
        for (vol, fd) in holds where !need.contains(vol) {
            Darwin.close(fd)
            holds[vol] = nil
        }
        for vol in need where holds[vol] == nil {
            let fd = Darwin.open(vol, O_RDONLY | O_DIRECTORY)
            if fd >= 0 { holds[vol] = fd }
        }
    }

    // MARK: integrity and duplicates

    /// Lines up an integrity check. It starts at once unless a job is using the same drive.
    func enqueueIntegrity(roots: [String], backups: [String], decode: Bool) {
        let names = roots.map { ($0 as NSString).lastPathComponent }
        var job = QueueJob(kind: .integrity, title: names.count == 1 ? "Check \(names[0])" : "Check \(names.count) folders",
                           detail: "Integrity\(decode ? ", decoding every frame" : "")")
        job.roots = roots
        job.backups = backups
        job.decode = decode
        enqueue(job)
    }

    /// Lines up a duplicate search.
    func enqueueDuplicates(minSize: Int64, scope: String) {
        var job = QueueJob(kind: .duplicates, title: "Find duplicates", detail: "\(scope)  ·  \(Fmt.bytes(minSize)) and up")
        job.minSize = minSize
        enqueue(job)
    }

    /// Lines up proxies for DaVinci Resolve for every video clip under the roots (see Proxies.swift).
    private func registerProxyRunner() {
        if runners[.proxies] == nil {
            ProxyJobs.shared.queue = self
            runners[.proxies] = ProxyJobs.shared.runner
        }
    }

    /// Lines up the proxies a copy asked for right away, so they show in the queue from the start.
    /// The job waits until the copy is verified; `settleProxies` then lets it run or marks it skipped.
    private func queueProxies(after copy: QueueJob) {
        guard copy.kind == .copy, copy.options.proxies.enabled, let dest = copy.dests.first else { return }
        registerProxyRunner()
        let names = copy.sources.map(\.name)
        var job = QueueJob(kind: .proxies, title: names.count == 1 ? "Proxies for \(names[0])" : "Proxies for \(names.count) items",
                           detail: "\(copy.options.proxies.summary)  ·  after the copy is verified")
        // The engine lays a source "A" out as "<destination>/A/…" (a single file as "<destination>/A").
        job.roots = copy.sources.map { TransferEngine.join(dest.path, $0.name) }
        job.dests = [dest]                   // holds the destination's drive, like the copy did
        job.options.proxies = copy.options.proxies
        job.after = copy.id
        enqueue(job)
    }

    /// When a copy ends: its waiting proxy job runs if every file verified, otherwise it's marked skipped.
    private func settleProxies(after id: UUID, state: QueueJob.State) {
        guard let i = queue.firstIndex(where: { $0.after == id && $0.kind == .proxies && $0.state == .waiting }) else {
            if state == .done { proxiesAfterCopy(id) }
            return
        }
        guard state == .done else {
            queue[i].state = .stopped
            queue[i].summary = state == .stopped ? "Skipped: the copy was stopped" : "Skipped: not every file verified"
            return
        }
        let roots = queue[i].roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else {
            queue[i].state = .stopped
            queue[i].summary = "Skipped: nothing to make proxies from"
            return
        }
        queue[i].roots = roots
        queue[i].after = nil
    }

    func enqueueProxies(roots: [String], settings: ProxySettings, title: String) {
        guard !roots.isEmpty else { return }
        registerProxyRunner()
        var job = QueueJob(kind: .proxies, title: title, detail: "\(settings.summary)  ·  Proxy folder beside each clip")
        job.roots = roots
        job.options.proxies = settings
        job.options.proxies.enabled = true
        enqueue(job)
    }

    // MARK: JPEGs from raw photos (same pattern as proxies; see RawPhotos.swift, PhotoQueue.swift)

    private func registerPhotoRunner() {
        if runners[.photos] == nil {
            PhotoJobs.shared.queue = self
            runners[.photos] = PhotoJobs.shared.runner
        }
    }

    /// Lines up the JPEGs a copy asked for, waiting until the copy is verified (`settlePhotos`).
    private func queuePhotos(after copy: QueueJob) {
        guard copy.kind == .copy, copy.options.photos.enabled, let dest = copy.dests.first else { return }
        registerPhotoRunner()
        let names = copy.sources.map(\.name)
        var job = QueueJob(kind: .photos, title: names.count == 1 ? "JPEGs for \(names[0])" : "JPEGs for \(names.count) items",
                           detail: "\(copy.options.photos.summary)  ·  after the copy is verified")
        job.roots = copy.sources.map { TransferEngine.join(dest.path, $0.name) }
        job.dests = [dest] + (copy.options.photos.outputFolder.map { [DestItem(path: $0)] } ?? [])
        job.options.photos = copy.options.photos
        job.after = copy.id
        enqueue(job)
    }

    /// When a copy ends: its waiting JPEG job runs if every file verified, otherwise it's marked skipped.
    private func settlePhotos(after id: UUID, state: QueueJob.State) {
        guard let i = queue.firstIndex(where: { $0.after == id && $0.kind == .photos && $0.state == .waiting }) else { return }
        guard state == .done else {
            queue[i].state = .stopped
            queue[i].summary = state == .stopped ? "Skipped: the copy was stopped" : "Skipped: not every file verified"
            return
        }
        let roots = queue[i].roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else {
            queue[i].state = .stopped
            queue[i].summary = "Skipped: nothing to make JPEGs from"
            return
        }
        queue[i].roots = roots
        queue[i].after = nil
    }

    func enqueuePhotos(roots: [String], settings: PhotoSettings, title: String) {
        guard !roots.isEmpty else { return }
        registerPhotoRunner()
        var job = QueueJob(kind: .photos, title: title, detail: "\(settings.summary)  ·  \(settings.placeText)")
        job.roots = roots
        job.dests = settings.outputFolder.map { [DestItem(path: $0)] } ?? []
        job.options.photos = settings
        job.options.photos.enabled = true
        enqueue(job)
    }

    // MARK: dailies (Dailies.swift, DailiesQueue.swift)

    private func registerDailiesRunner() {
        if runners[.dailies] == nil {
            DailiesJobs.shared.queue = self
            runners[.dailies] = DailiesJobs.shared.runner
        }
    }

    /// Lines up the dailies the form asked for, waiting on the copy like proxies do.
    private func queueDailies(after copy: QueueJob) {
        guard copy.kind == .copy, dailies.enabled, let dest = copy.dests.first else { return }
        registerDailiesRunner()
        var settings = dailies
        settings.folder = settings.outputFolder()
        let names = copy.sources.map(\.name)
        var job = QueueJob(kind: .dailies, title: names.count == 1 ? "Dailies for \(names[0])" : "Dailies for \(names.count) items",
                           detail: "\(settings.summary)  ·  after the copy is verified")
        job.roots = copy.sources.map { TransferEngine.join(dest.path, $0.name) }
        job.dests = [dest]
        job.dailies = settings
        job.after = copy.id
        enqueue(job)
    }

    /// When a copy ends: its waiting dailies run if every file verified, otherwise they're marked skipped.
    private func settleDailies(after id: UUID, state: QueueJob.State) {
        guard let i = queue.firstIndex(where: { $0.after == id && $0.kind == .dailies && $0.state == .waiting }) else { return }
        guard state == .done else {
            queue[i].state = .stopped
            queue[i].summary = state == .stopped ? "Skipped: the copy was stopped" : "Skipped: not every file verified"
            return
        }
        let roots = queue[i].roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else {
            queue[i].state = .stopped
            queue[i].summary = "Skipped: nothing to make dailies from"
            return
        }
        queue[i].roots = roots
        queue[i].after = nil
    }

    func enqueueDailies(roots: [String], settings: DailiesSettings, title: String) {
        guard !roots.isEmpty else { return }
        registerDailiesRunner()
        var s = settings
        s.folder = s.outputFolder()
        var job = QueueJob(kind: .dailies, title: title,
                           detail: "\(s.summary)  ·  \((s.folder as NSString).abbreviatingWithTildeInPath)")
        job.roots = roots
        job.dailies = s
        enqueue(job)
    }

    /// Back to an empty setup screen.
    func reset() {
        sources = []
        destinations = []
        plans = [:]
        conflict = .skip
        namePrefix = ""
        mode = 0
        inspectID = nil
    }

    // MARK: copy setup

    var totalBytes: Int64 { sources.reduce(0) { $0 + $1.bytes } }
    var totalFiles: Int { sources.reduce(0) { $0 + $1.files } }
    var allSized: Bool { sources.allSatisfy { $0.sized } }

    private var options: TransferOptions {
        var o = TransferOptions(hash: hash, verify: verify, conflict: conflict, includeHidden: includeHidden,
                                skipClutter: true, writeLists: writeLists)
        o.proxies = proxies
        o.photos = photos
        o.report = report
        o.namePrefix = NamePrefix.clean(namePrefix)
        return o
    }

    /// Why Start is unavailable, or nil when everything is ready.
    var blocker: String? {
        if sources.isEmpty { return "Add the files or folders to copy." }
        if destinations.isEmpty { return "Add at least one destination folder." }
        if !allSized { return "Measuring what you picked…" }
        for d in destinations {
            for s in sources where d.path == s.path || d.path.hasPrefix(s.path + "/") {
                return "\(d.name) is inside \(s.name). Pick a destination outside what you're copying."
            }
            if d.total > 0 && d.free < totalBytes {
                return "\(d.volumeName.isEmpty ? d.name : d.volumeName) has \(Fmt.bytes(d.free)) free; this copy needs \(Fmt.bytes(totalBytes))."
            }
        }
        return nil
    }

    func addSources(_ urls: [URL]) {
        for url in urls {
            let path = url.standardizedFileURL.path
            guard !sources.contains(where: { $0.path == path }) else { continue }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            sources.append(SourceItem(path: path, isFolder: isDir.boolValue))
            let o = options
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let plan = TransferPlanner.build(sources: [path], options: o)
                Task { @MainActor in
                    guard let self, let i = self.sources.firstIndex(where: { $0.path == path }) else { return }
                    self.sources[i].files = plan.fileCount
                    self.sources[i].bytes = plan.totalBytes
                    self.sources[i].sized = true
                    self.plans[path] = (plan, Date(), o.includeHidden)
                }
            }
        }
    }

    func removeSource(_ path: String) {
        sources.removeAll { $0.path == path }
        plans[path] = nil
    }

    func addDestination(_ url: URL) {
        guard destinations.count < 3 else { return }
        let path = url.standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue,
              !destinations.contains(where: { $0.path == path }) else { return }
        var item = DestItem(path: path)
        if let rv = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeTotalCapacityKey,
                                                      .volumeAvailableCapacityForImportantUsageKey,
                                                      .volumeAvailableCapacityKey]) {
            item.volumeName = rv.volumeName ?? ""
            item.total = Int64(rv.volumeTotalCapacity ?? 0)
            item.free = max(Int64(rv.volumeAvailableCapacity ?? 0), rv.volumeAvailableCapacityForImportantUsage ?? 0)
        }
        destinations.append(item)
    }

    func removeDestination(_ path: String) {
        destinations.removeAll { $0.path == path }
    }

    func chooseSources() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Add"
        panel.message = "Choose the files and folders to copy"
        if panel.runModal() == .OK { addSources(panel.urls) }
    }

    func chooseDestination() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Copy Here"
        panel.message = "Choose a folder to copy into"
        if panel.runModal() == .OK, let url = panel.url { addDestination(url) }
    }

    /// Dropped items: folders can be either side, so the drop target decides.
    func handleDrop(_ urls: [URL], asDestination: Bool) {
        if asDestination { for u in urls { addDestination(u) } } else { addSources(urls) }
    }

    private func verifyText(_ v: VerifyMode) -> String {
        switch v {
        case .destination: return "verifying each destination"
        case .both: return "verifying source and destinations"
        case .off: return "not verifying"
        }
    }

    /// Starts the copy now, or lines it up behind whatever is running.
    func enqueueCopy() {
        guard blocker == nil else { return }
        let o = options
        let n = sources.count
        let destText = destinations.map { $0.volumeName.isEmpty ? $0.name : $0.volumeName }.joined(separator: " and ")
        let title = n == 1 ? "Copy \(sources[0].name)" : "Copy \(n) items"
        var job = QueueJob(kind: .copy, title: title,
                           detail: "\(Fmt.bytes(totalBytes)) to \(destText)  ·  \(o.hash.title)  ·  \(verifyText(o.verify))")
        job.options = o
        job.sources = sources
        job.dests = destinations
        job.destNames = destinations.map { $0.volumeName.isEmpty ? $0.name : "\($0.volumeName) · \($0.name)" }
        job.bytes = totalBytes * (o.verify == .off ? 1 : 2)
        // The folders were listed when they were added; reuse that so the copy starts at once.
        var merged = TransferPlan()
        var oldest = Date()
        var reusable = true
        for s in sources {
            guard let p = plans[s.path], p.hidden == o.includeHidden else { reusable = false; break }
            merged.entries += p.plan.entries
            merged.fileCount += p.plan.fileCount
            merged.totalBytes += p.plan.totalBytes
            merged.unreadable += p.plan.unreadable
            oldest = min(oldest, p.at)
        }
        if reusable {
            merged.entries.sort { $0.rel < $1.rel }
            job.plan = merged
            job.planAt = oldest
        }
        sources = []
        destinations = []
        plans = [:]
        conflict = .skip
        namePrefix = ""
        enqueue(job)
        queueProxies(after: job)
        queuePhotos(after: job)
        queueDailies(after: job)
    }

    /// The copy settings as the form has them now (saved into presets).
    var formOptions: TransferOptions { options }

    /// Puts a preset's copy settings into the form. Keep in step with `options`.
    func applyFormOptions(_ o: TransferOptions) {
        hash = o.hash
        verify = o.verify
        conflict = o.conflict
        includeHidden = o.includeHidden
        writeLists = o.writeLists
        proxies = o.proxies
        photos = o.photos
        report = o.report
        namePrefix = o.namePrefix
    }

    /// Lines up a copy with explicit inputs (offload presets). The job lists its sources when it starts.
    @discardableResult
    func enqueueCopy(sources srcs: [String], dests: [String], options o: TransferOptions, title: String,
                     detail: String? = nil, bytes: Int64 = 0) -> UUID {
        let items = dests.map { path -> DestItem in
            var item = DestItem(path: path)
            let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeNameKey, .volumeTotalCapacityKey,
                                                                              .volumeAvailableCapacityKey])
            item.volumeName = rv?.volumeName ?? ""
            item.total = Int64(rv?.volumeTotalCapacity ?? 0)
            item.free = Int64(rv?.volumeAvailableCapacity ?? 0)
            return item
        }
        let destText = items.map { $0.volumeName.isEmpty ? $0.name : $0.volumeName }.joined(separator: " and ")
        var job = QueueJob(kind: .copy, title: title,
                           detail: detail ?? "\(destText)  ·  \(o.hash.title)  ·  \(verifyText(o.verify))")
        job.options = o
        job.sources = srcs.map { path -> SourceItem in
            var isDir: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
            return SourceItem(path: path, isFolder: isDir.boolValue)
        }
        job.dests = items
        job.destNames = items.map { $0.volumeName.isEmpty ? $0.name : "\($0.volumeName) · \($0.name)" }
        job.bytes = bytes
        enqueue(job)
        queueProxies(after: job)
        queuePhotos(after: job)
        return job.id
    }

    /// Lines up a copy of an exact list of files (a card's new files); it's never listed again.
    @discardableResult
    func enqueueExact(plan: TransferPlan, source: String, dests: [String], options o: TransferOptions, title: String) -> UUID {
        let items = dests.map { path -> DestItem in
            var item = DestItem(path: path)
            let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeNameKey, .volumeTotalCapacityKey,
                                                                              .volumeAvailableCapacityKey])
            item.volumeName = rv?.volumeName ?? ""
            item.total = Int64(rv?.volumeTotalCapacity ?? 0)
            item.free = Int64(rv?.volumeAvailableCapacity ?? 0)
            return item
        }
        let destText = items.map { $0.volumeName.isEmpty ? $0.name : $0.volumeName }.joined(separator: " and ")
        var job = QueueJob(kind: .copy, title: title,
                           detail: "\(Fmt.bytes(plan.totalBytes)) to \(destText)  ·  \(o.hash.title)  ·  \(verifyText(o.verify))")
        job.options = o
        job.sources = [SourceItem(path: source, files: plan.fileCount, bytes: plan.totalBytes, sized: true, isFolder: true)]
        job.dests = items
        job.destNames = items.map { $0.volumeName.isEmpty ? $0.name : "\($0.volumeName) · \($0.name)" }
        job.bytes = plan.totalBytes * (o.verify == .off ? 1 : 2)
        job.plan = plan
        job.planAt = Date.distantFuture      // an exact list of files; never listed again
        enqueue(job)
        return job.id
    }

    // MARK: check a copy

    func chooseFolder(original isOriginal: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        panel.message = isOriginal ? "Choose the original folder" : "Choose the copy to check"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if isOriginal { original = url.standardizedFileURL.path } else { copyFolder = url.standardizedFileURL.path }
    }

    /// Swaps which folder is the original (the source) and which is the copy being checked.
    func swapCheckFolders() {
        let a = original
        original = copyFolder
        copyFolder = a
    }

    /// The name of the drive a path is on ("Footage SSD"), for labels.
    static func driveName(_ path: String) -> String {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? ""
    }

    func setCheckFolder(_ url: URL, original isOriginal: Bool) {
        var isDir: ObjCBool = false
        let path = url.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return }
        if isOriginal { original = path } else { copyFolder = path }
    }

    var checkBlocker: String? {
        guard let a = original, let b = copyFolder else { return "Choose the original folder and the copy." }
        if a == b { return "Those are the same folder." }
        return nil
    }

    /// Starts the check now, or lines it up behind whatever is running.
    func enqueueCheck() {
        guard checkBlocker == nil, let a = original, let b = copyFolder else { return }
        let copyName = (b as NSString).lastPathComponent, originalName = (a as NSString).lastPathComponent
        var job = QueueJob(kind: .check, title: "Check copy \(copyName)",
                           detail: "Copy \(copyName) checked against original \(originalName)  ·  \(checkFull ? "checksums" : "names and sizes")")
        job.options = options
        job.original = a
        job.copy = b
        job.full = checkFull
        original = nil
        copyFolder = nil
        enqueue(job)
    }

    /// Copies what a check found missing into the copy folder, keeping the folder structure.
    /// Files that exist but differ are left for you to decide.
    func copyMissing(from job: QueueJob) {
        guard let result = job.checkResult, !result.missing.isEmpty else { return }
        var plan = TransferPlan()
        for m in result.missing {
            let src = TransferEngine.join(job.original, m.rel)
            var st = stat()
            guard lstat(src, &st) == 0 else { continue }
            plan.entries.append(PlanEntry(source: src, rel: m.rel, kind: .file, size: Int64(st.st_size),
                                          modified: Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))))
            plan.fileCount += 1
            plan.totalBytes += Int64(st.st_size)
        }
        guard plan.fileCount > 0 else { return }
        let name = (job.copy as NSString).lastPathComponent
        let from = (job.original as NSString).lastPathComponent
        var next = QueueJob(kind: .copy, title: "Copy \(Fmt.count(plan.fileCount)) missing file\(plan.fileCount == 1 ? "" : "s") into \(name)",
                            detail: "From original \(from) → into copy \(name)  ·  \(Fmt.bytes(plan.totalBytes))  ·  \(hash.title)  ·  verifying")
        next.options = TransferOptions(hash: hash, verify: verify == .off ? .destination : verify, conflict: .skip,
                                       includeHidden: includeHidden, skipClutter: true, writeLists: writeLists)
        next.sources = [SourceItem(path: job.original, files: plan.fileCount, bytes: plan.totalBytes, sized: true, isFolder: true)]
        next.dests = [DestItem(path: job.copy)]
        next.destNames = [name]
        next.bytes = plan.totalBytes * 2
        next.plan = plan
        next.planAt = Date.distantFuture      // an exact list of files; never listed again
        enqueue(next)
        inspectID = next.id
    }
}
