import Foundation
import AppKit
import UniformTypeIdentifiers

/// State for the Integrity screen.
@MainActor
final class IntegrityModel: ObservableObject {
    enum Phase { case setup, running, done }
    enum Filter: Int { case problems, all }

    @Published private(set) var roots: [String] = []
    @Published private(set) var backups: [String] = []
    @Published var decode = UserDefaults.standard.bool(forKey: "integrityDecode") {
        didSet { UserDefaults.standard.set(decode, forKey: "integrityDecode") }
    }
    /// A PDF report saved when a check finishes (on unless turned off).
    @Published var report = UserDefaults.standard.object(forKey: "integrityReport") as? Bool ?? true {
        didSet { UserDefaults.standard.set(report, forKey: "integrityReport") }
    }
    @Published private(set) var reportPaths: [String] = []
    @Published private(set) var writingReport = false
    private var reportWanted = false
    private var checkedDecode = false

    @Published private(set) var phase: Phase = .setup
    @Published private(set) var snap = IntegrityScan.Snapshot()
    @Published private(set) var items: [IntegrityItem] = []
    @Published var filter: Filter = .problems
    @Published var expanded: Set<Int> = []
    @Published private(set) var speed: Double = 0              // bytes per second checked, smoothed
    @Published private(set) var graph: [Double] = []           // MB/s over the whole run, thinned as it grows
    @Published private(set) var eta: String?
    @Published private(set) var limit: (text: String, warning: Bool)?
    @Published private(set) var hunting = false
    @Published private(set) var restoring: Set<String> = []
    @Published private(set) var message: String?

    /// Names of the drives Stowmap has mapped (set by the app).
    var scannedDrives: (@MainActor () -> [String])?

    /// The drives and backup folders the last search for other copies covered.
    @Published private(set) var searchedPlaces: [String] = []

    /// Asks for a folder that holds other copies, then looks again.
    func addBackupAndSearch() {
        let before = backups.count
        choose(backup: true)
        if backups.count > before { huntCopies() }
    }

    /// Paths of files with this name on the drives Stowmap has mapped (set by the app).
    var findOnDrives: (@MainActor (Set<String>) -> [String: [(path: String, volume: String, size: Int64)]])?

    private var scan: IntegrityScan?
    private var timer: Timer?
    private var lastBytes: Int64 = 0
    private var lastTick = Date()
    private var window: [(time: Date, read: UInt64, readBytes: Int64, done: Int64, files: Int)] = []
    private var graphStride = 1
    private var pending = 0.0
    private var pendingCount = 0
    private var expected: DeviceClass?
    private var rootName = ""

    var isBusy: Bool { phase == .running || hunting }

    static let appleSilicon: Bool = {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm64", &v, &size, nil, 0) == 0 && v == 1
    }()
    var fraction: Double { snap.fraction }
    var problems: [IntegrityItem] { items.filter(\.isProblem) }
    var shown: [IntegrityItem] {
        let list = filter == .problems ? problems : items
        return list.sorted { a, b in
            if a.finding.verdict != b.finding.verdict { return a.finding.verdict > b.finding.verdict }
            return a.rel.localizedStandardCompare(b.rel) == .orderedAscending
        }
    }

    var statusLine: String {
        switch phase {
        case .setup: return "Find damaged files"
        case .running:
            if snap.phase == .listing { return "Listing  \(Fmt.count(snap.listed)) files" }
            return ["\(Fmt.pct(snap.fraction))  ·  \(Fmt.count(snap.filesDone)) of \(Fmt.count(snap.filesTotal))", eta]
                .compactMap { $0 }.joined(separator: "  ·  ")
        case .done:
            let bad = problems.count
            return bad == 0 ? "\(Fmt.count(items.count)) files, nothing wrong" : "\(bad) need\(bad == 1 ? "s" : "") attention"
        }
    }

    // MARK: setup

    func add(_ urls: [URL], backup: Bool) {
        for u in urls {
            var isDir: ObjCBool = false
            let path = u.standardizedFileURL.path
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { continue }
            if backup { if !backups.contains(path) { backups.append(path) } }
            else if !roots.contains(path) { roots.append(path) }
        }
    }

    func remove(_ path: String) {
        roots.removeAll { $0 == path }
        backups.removeAll { $0 == path }
    }

    func choose(backup: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = backup ? "Use as Backup" : "Check"
        panel.message = backup ? "Choose folders that hold other copies (cold storage, a second drive)"
                               : "Choose the folders to check"
        if panel.runModal() == .OK { add(panel.urls, backup: backup) }
    }

    // MARK: run

    /// The shared queue that schedules checks alongside copies and duplicate searches.
    weak var queue: TransferModel?
    private var jobID: UUID?

    /// Lines the check up in the shared queue; it starts at once unless its drive is busy.
    func start() {
        guard !roots.isEmpty else { return }
        guard let queue else { begin(roots: roots, backups: backups, decode: decode, job: nil); return }
        queue.enqueueIntegrity(roots: roots, backups: backups, decode: decode)
        if phase != .running && jobID == nil && queue.waiting(.integrity) > 0 {
            message = "Added to the queue. It starts when the drive it reads is free."
        }
    }

    /// Called by the queue when this check's turn comes.
    func begin(_ job: QueueJob) { begin(roots: job.roots, backups: job.backups, decode: job.decode, job: job.id) }

    private func begin(roots: [String], backups: [String], decode: Bool, job: UUID?) {
        guard phase != .running else { return }
        self.roots = roots
        self.backups = backups
        jobID = job
        checkedDecode = decode
        reportPaths = []
        reportWanted = false
        let s = IntegrityScan(options: CheckOptions(decode: decode))
        scan = s
        items = []
        expanded = []
        message = nil
        graph = []
        graphStride = 1
        pending = 0
        pendingCount = 0
        speed = 0
        eta = nil
        limit = nil
        window = []
        lastBytes = 0
        lastTick = Date()
        filter = .all
        snap = IntegrityScan.Snapshot()
        phase = .running
        expected = Hardware.expected(forPath: roots[0])
        rootName = (roots[0] as NSString).lastPathComponent
        if let v = (try? URL(fileURLWithPath: roots[0]).resourceValues(forKeys: [.volumeNameKey]))?.volumeName { rootName = v }
        let paths = roots
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            s.run(roots: paths)
            Task { @MainActor in self?.finished() }
        }
    }

    func pause() { scan?.pause(); snap.paused = true }
    func resume() { scan?.resume(); snap.paused = false }
    func stop() { scan?.cancel() }

    func reset() {
        guard phase != .running else { return }
        phase = .setup
        items = []
        snap = IntegrityScan.Snapshot()
        message = nil
    }

    private func tick() {
        guard let s = scan else { return }
        let new = s.results(from: items.count)
        if !new.isEmpty { items.append(contentsOf: new) }
        let now = Date()
        let st = s.snapshot()
        let dt = now.timeIntervalSince(lastTick)
        if dt > 0.2 && st.phase == .checking {
            let instant = st.paused ? 0 : max(0, Double(st.bytesDone - lastBytes) / dt)
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            plot(instant / 1_000_000)
            lastBytes = st.bytesDone
            lastTick = now
            let left = Double(st.bytesTotal - st.bytesDone)
            let recent = window.count >= 6 ? window.suffix(20) : []
            if let first = recent.first, let last = recent.last, last.time > first.time {
                let rate = Double(last.done - first.done) / last.time.timeIntervalSince(first.time)
                eta = rate > 0 && !st.paused ? ETA.text(left / rate) : nil
            }
            let io = s.meter.totals
            window.append((now, io.nanos, io.bytes, st.bytesDone, st.filesDone))
            if window.count > 40 { window.removeFirst(window.count - 40) }
            judgeLimit(st, stall: s.meter.takeStall())
        }
        snap = st
        if let id = jobID {
            queue?.externalProgress(id, fraction: st.fraction, bytes: st.bytesTotal, line: statusLine, speed: speed,
                                    eta: eta, paused: st.paused)
        }
    }

    /// Whole-run graph: neighbours are averaged together as it grows, so it always fits.
    private func plot(_ v: Double) {
        pending += v
        pendingCount += 1
        guard pendingCount >= graphStride else { return }
        graph.append(pending / Double(pendingCount))
        pending = 0
        pendingCount = 0
        if graph.count >= 480 {
            var half: [Double] = []
            half.reserveCapacity(graph.count / 2)
            var k = 0
            while k + 1 < graph.count {
                let a: Double = graph[k], b: Double = graph[k + 1]
                half.append((a + b) / 2)
                k += 2
            }
            graph = half
            graphStride *= 2
        }
    }

    /// What is holding the check back right now, and whether that is worth a warning.
    private func judgeLimit(_ st: IntegrityScan.Snapshot, stall: (seconds: Double, file: String)) {
        if stall.seconds >= 3 {
            limit = ("The drive stopped answering for \(Int(stall.seconds)) s while reading \(stall.file). That usually means a failing disk, a drive spinning up, or a dropped network connection.", true)
            return
        }
        guard window.count >= 10, let first = window.first, let last = window.last, !st.paused else { return }
        let wall = last.time.timeIntervalSince(first.time)
        guard wall > 2 else { return }
        let readSecs = Double(last.read &- first.read) / 1e9
        let readBytes = Double(last.readBytes - first.readBytes)
        let files = max(1, last.files - first.files)
        let share = readSecs / (wall * Double(max(1, st.workers)))
        let busy = st.current.first { !$0.name.isEmpty }
        let activity = (busy?.activity ?? "").lowercased()
        if share >= 0.6 {
            let mbps = readSecs > 0 ? readBytes / readSecs / 1_000_000 : 0
            let avg = Int64(Double(last.done - first.done) / Double(files))
            if avg < 1_000_000 && files >= 20 {
                limit = ("Limit right now: lots of small files. Each one costs a round trip to \(rootName), so the time goes on waiting, not reading.", false)
            } else if let note = Pace.transferNote(name: rootName, verb: "reading", mbps: mbps, expected: expected, averageFileBytes: max(avg, 8_000_000)) {
                limit = ("Limit right now: the drive. " + note, true)
            } else if let e = expected {
                limit = ("Limit right now: \(rootName), reading at \(Int(mbps.rounded())) MB/s. That is full speed for \(e.label).", false)
            } else {
                limit = ("Limit right now: \(rootName), reading at \(Int(mbps.rounded())) MB/s.", false)
            }
        } else if share <= 0.35 {
            let what: String
            if activity.contains("decod") { what = "decoding video frames" }
            else if activity.contains("frame") { what = "parsing video frames" }
            else if activity.contains("list") || activity.contains("checksum") { what = "computing checksums" }
            else if activity.contains("picture") { what = "decoding pictures" }
            else if activity.contains("database") { what = "checking databases" }
            else if activity.contains("unpack") || activity.contains("checking ") { what = "unpacking archives" }
            else { what = "checking file contents" }
            let more = st.workers > 1 ? " \(st.workers) files are being checked at once." : ""
            if what == "decoding video frames" {
                limit = (Self.appleSilicon
                    ? "Limit right now: video decoding. H.264, HEVC and ProRes decode on this Mac's media engine, a separate chip from the GPU, so GPU meters stay near zero. The drive is waiting on the decoder, which is expected.\(more)"
                    : "Limit right now: the processor, decoding video. Intel Macs decode ProRes and most other codecs on the processor. The drive is waiting on it, which is expected.\(more)", false)
            } else {
                limit = ("Limit right now: the processor, \(what). The drive is waiting on it, which is expected.\(more)", false)
            }
        } else {
            limit = ("Reading and checking are evenly matched; neither is holding the other back.", false)
        }
    }

    private func finished() {
        timer?.invalidate()
        timer = nil
        guard let s = scan else { return }
        let rest = s.results(from: items.count)
        items.append(contentsOf: rest)
        snap = s.snapshot()
        speed = 0
        eta = nil
        phase = .done
        if let id = jobID {
            let stopped = snap.phase == .stopped
            queue?.externalFinished(id, state: stopped ? .stopped : (problems.isEmpty ? .done : .attention),
                                    summary: stopped ? "Stopped" : statusLine)
            jobID = nil
        }
        filter = problems.isEmpty ? .all : .problems
        NSSound(named: problems.isEmpty ? "Glass" : "Basso")?.play()
        reportWanted = report && snap.phase != .stopped && !items.isEmpty
        // With problems, the report waits for the search for clean copies so it can name them.
        if problems.isEmpty { writeReport() } else { huntCopies() }
    }

    // MARK: PDF report

    private var reportInput: IntegrityReport.Input {
        IntegrityReport.Input(roots: roots, items: items, started: snap.started, finished: snap.finished ?? Date(),
                              decode: checkedDecode, stopped: snap.phase == .stopped)
    }

    /// Saves the PDF report in each checked folder (or Documents/Stowmap Reports), once per check.
    private func writeReport() {
        guard reportWanted else { return }
        reportWanted = false
        writingReport = true
        let input = reportInput
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let paths = IntegrityReport.make(input)
            Task { @MainActor in
                guard let self else { return }
                self.writingReport = false
                self.reportPaths = paths
                if self.message == nil, paths.isEmpty {
                    self.message = "The report couldn't be saved. Use Save PDF Report to pick a place."
                }
            }
        }
    }

    /// Save PDF Report…: the report as it stands now (including any restores), wherever you choose.
    func saveReport() {
        let input = reportInput
        let panel = NSSavePanel()
        panel.nameFieldStringValue = IntegrityReport.suggestedName(input)
        panel.allowedContentTypes = [.pdf]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        writingReport = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let data = IntegrityReport.data(input)
            let ok = (try? data?.write(to: url, options: .atomic)) != nil && data != nil
            Task { @MainActor in
                guard let self else { return }
                self.writingReport = false
                if ok { self.reportPaths = [url.path] + self.reportPaths.filter { $0 != url.path } }
                else { self.message = "The report couldn't be saved there." }
            }
        }
    }

    // MARK: other copies

    /// Looks for other copies of every problem file on the mapped drives and in the backup folders,
    /// checks each one the same way, and compares it with the damaged file.
    func huntCopies() {
        let targets = problems
        guard !targets.isEmpty, !hunting else { return }
        hunting = true
        searchedPlaces = (scannedDrives?() ?? []) + backups.map { ($0 as NSString).lastPathComponent }
        let names = Set(targets.map(\.name))
        let onDrives = findOnDrives?(names) ?? [:]
        let folders = backups
        for t in targets { setItem(t.id) { $0.lookingForCopies = true } }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fromBackups = CopyHunt.backups(folders, names: names, keepGoing: { true })
            for t in targets {
                var seen = Set<String>()
                var candidates: [(String, String, Int64)] = []
                func addCandidate(_ path: String, _ volume: String, _ size: Int64) {
                    let p = (path as NSString).standardizingPath
                    guard p != (t.path as NSString).standardizingPath, !seen.contains(p) else { return }
                    seen.insert(p)
                    candidates.append((p, volume, size))
                }
                for c in onDrives[t.name] ?? [] { addCandidate(c.path, c.volume, c.size) }
                for p in fromBackups[t.name] ?? [] {
                    let size = ((try? FileManager.default.attributesOfItem(atPath: p))?[.size] as? NSNumber)?.int64Value ?? 0
                    let vol = (try? URL(fileURLWithPath: p).resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? ""
                    addCandidate(p, vol, size)
                }
                // Same size first: a copy the same length is the likeliest clean one.
                candidates.sort { abs($0.2 - t.size) < abs($1.2 - t.size) }
                let copies = candidates.prefix(6).map { CopyCheck(path: $0.0, volume: $0.1, size: $0.2) }
                Task { @MainActor in self?.setItem(t.id) { $0.copies = copies } }
                for c in copies {
                    let finding = IntegrityChecker.check(path: c.path, manifest: nil, options: CheckOptions(), meter: nil,
                                                         progress: CheckProgress(), keepGoing: { true })
                    let cmp = CopyHunt.compare(t.path, c.path, keepGoing: { true })
                    Task { @MainActor in
                        self?.setItem(t.id) { item in
                            guard let i = item.copies.firstIndex(where: { $0.path == c.path }) else { return }
                            item.copies[i].finding = finding
                            item.copies[i].sameBytes = cmp.same
                            item.copies[i].differences = cmp.text
                        }
                    }
                }
                Task { @MainActor in self?.setItem(t.id) { $0.lookingForCopies = false } }
            }
            Task { @MainActor in
                self?.hunting = false
                self?.writeReport()
            }
        }
    }

    private func setItem(_ id: Int, _ change: (inout IntegrityItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    /// Puts the clean copy where the damaged file was, keeps the damaged one beside it, checks the result.
    func restore(_ item: IntegrityItem, from copy: CopyCheck) {
        guard !restoring.contains(item.path) else { return }
        restoring.insert(item.path)
        let target = item.path, clean = copy.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result: Result<String, Error>
            do { result = .success(try CopyHunt.restore(clean: clean, over: target)) } catch { result = .failure(error) }
            let finding = IntegrityChecker.check(path: target, manifest: nil, options: CheckOptions(), meter: nil,
                                                 progress: CheckProgress(), keepGoing: { true })
            Task { @MainActor in
                guard let self else { return }
                self.restoring.remove(target)
                switch result {
                case .success(let kept):
                    self.setItem(item.id) { i in
                        i.finding = finding
                        i.restoredFrom = clean
                        i.copies = []
                    }
                    self.message = "Restored \(item.name). The damaged file is kept as “\((kept as NSString).lastPathComponent)”. Resolve and Premiere find the clean copy at the same path; if a clip still shows the old frames, relink or refresh it."
                case .failure(let e):
                    self.message = "\(item.name) wasn't restored: \(e.localizedDescription)"
                }
            }
        }
    }

    /// Saves what still decodes of a damaged picture beside it. The original is left as it is.
    func salvage(_ item: IntegrityItem) {
        guard !restoring.contains(item.path) else { return }
        restoring.insert(item.path)
        let path = item.path
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try Salvage.picture(path) }
            Task { @MainActor in
                guard let self else { return }
                self.restoring.remove(path)
                switch result {
                case .success(let s):
                    let pct = Int((s.kept * 100).rounded())
                    self.message = pct >= 100
                        ? "Saved “\((s.path as NSString).lastPathComponent)”. The whole picture decoded; check it for colour bands or shifted blocks, which damage can leave behind."
                        : "Saved “\((s.path as NSString).lastPathComponent)”: the top \(pct)% of the picture. The rest was lost with the damaged data."
                    Finder.reveal(s.path)
                case .failure(let e):
                    self.message = "\(item.name) couldn't be salvaged: \(e.localizedDescription)"
                }
            }
        }
    }

    func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    // MARK: report

    func exportReport() {
        let panel = NSSavePanel()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HHmm"
        panel.nameFieldStringValue = "Integrity \(rootName) \(stamp.string(from: Date())).csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        var lines = ["Status,File,Folder,Size,Format,How checked,Problem,Clean copy"]
        for i in items.sorted(by: { $0.rel < $1.rel }) {
            let clean = i.restoredFrom ?? i.copies.first(where: \.isClean)?.path ?? ""
            lines.append([i.finding.verdict.title, i.name, i.folder, String(i.size), i.finding.format, i.finding.method,
                          i.finding.detail, clean].map(q).joined(separator: ","))
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
    }
}
