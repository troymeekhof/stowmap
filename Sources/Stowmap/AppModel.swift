import SwiftUI
import AppKit

// MARK: - Saved index (last scan of each drive, reopened instantly)

private struct CachedNode: Codable {
    var n: String
    var k: UInt8
    var h: Bool
    var s: Int64
    var c: Int
    var ch: [CachedNode]?
    var l: Int64? = nil      // file length, for duplicate matching (absent in older saves)
}

private struct CachedScan: Codable {
    var version = 1
    var root: CachedNode
    var types: [TypeStat]
    var largest: [LargeFile]
    var date: Date
    var duration: TimeInterval
    var denied: Int
}

enum ScanStore {
    private static var dir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("Stowmap/Index", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private static func url(_ v: Volume) -> URL { dir.appendingPathComponent(v.cacheKey + ".stowmap") }

    /// Keeps everything that matters for browsing; rolls up entries too small to see on the map.
    private static func pack(_ n: FileNode, floor: Int64) -> CachedNode {
        var kids: [CachedNode] = []
        var restBytes: Int64 = 0
        var restCount = 0
        for c in n.children {
            if c.size >= floor || c.kind == .hiddenSpace {
                kids.append(pack(c, floor: floor))
            } else {
                restBytes += c.size
                restCount += c.fileCount
            }
        }
        if restBytes > 0 {
            kids.append(CachedNode(n: "Smaller items", k: FileNode.Kind.smallFiles.rawValue, h: false,
                                   s: restBytes, c: restCount, ch: nil))
        }
        return CachedNode(n: n.name, k: n.kind.rawValue, h: n.isHidden, s: n.size, c: n.fileCount,
                          ch: kids.isEmpty ? nil : kids, l: n.logical > 0 ? n.logical : nil)
    }

    private static func unpack(_ c: CachedNode) -> FileNode {
        let node = FileNode(name: c.n, kind: FileNode.Kind(rawValue: c.k) ?? .file, isHidden: c.h,
                            size: c.s, fileCount: c.c)
        node.logical = c.l ?? 0
        if let ch = c.ch {
            node.children = ch.map { sub in
                let k = unpack(sub)
                k.parent = node
                return k
            }
            // The "Smaller items" roll-up is appended last by pack(); keep largest-first order.
            node.children.sort { $0.size > $1.size }
        }
        return node
    }

    static func save(_ r: ScanResult, for v: Volume) {
        let floor = max(1_000_000, r.root.size / 400_000)
        let cached = CachedScan(root: pack(r.root, floor: floor), types: Array(r.types.prefix(400)),
                                largest: r.largest, date: r.date, duration: r.duration, denied: r.denied)
        guard let json = try? JSONEncoder().encode(cached),
              let packed = try? (json as NSData).compressed(using: .lzfse) else { return }
        try? (packed as Data).write(to: url(v), options: .atomic)
    }

    static func load(for v: Volume) -> ScanResult? {
        guard let packed = try? Data(contentsOf: url(v)),
              let json = try? (packed as NSData).decompressed(using: .lzfse),
              let cached = try? JSONDecoder().decode(CachedScan.self, from: json as Data),
              cached.version == 1 else { return nil }
        let root = unpack(cached.root)
        root.rootPath = v.path
        return ScanResult(root: root, types: cached.types, largest: cached.largest, date: cached.date,
                          duration: cached.duration, denied: cached.denied, fromCache: true)
    }

    static func remove(for v: Volume) { try? FileManager.default.removeItem(at: url(v)) }
}

// MARK: - One drive's scan + navigation state

@MainActor
final class ScanSession: ObservableObject, Identifiable {
    enum Phase { case idle, scanning, done }

    @Published var volume: Volume
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var result: ScanResult?
    @Published var focus: FileNode?
    @Published private(set) var progress = ScanProgress()
    @Published private(set) var recentPaths: [String] = []   // newest first, for the scanning view
    private(set) var startedAt: Date?
    private var basisBytes: Int64?                 // what the previous scan of this drive added up to
    /// A quiet note when mapping is well under what this drive or link usually manages.
    @Published private(set) var paceNote: String?
    private var expectedClass: DeviceClass?
    private var rateMark: (date: Date, files: Int)?
    @Published private(set) var collected: [FileNode] = []
    @Published var trashError: String?
    /// Items that couldn't be moved to a Trash because their volume has none. They wait here
    /// until the user approves erasing them for good, or cancels.
    @Published private(set) var pendingDelete: [FileNode] = []
    @Published private(set) var deleting = false
    var onNeedsPermanentDelete: (() -> Void)?
    @Published private(set) var revision = 0      // bumps when the tree changes in place

    nonisolated let id: String
    private var ctx: ScanContext?
    private var timer: Timer?
    /// Called when this session gains or replaces a result, so the app can account for sibling shares.
    var onResultChanged: (() -> Void)?
    /// Called when a scan starts, and when it ends for any reason (finished or cancelled).
    var onScanStateChanged: (() -> Void)?

    init(volume: Volume) {
        self.volume = volume
        self.id = volume.id
        let v = volume
        Task.detached(priority: .utility) { [weak self] in
            guard let cached = ScanStore.load(for: v) else { return }
            await self?.adoptCached(cached)
        }
    }

    private func adoptCached(_ r: ScanResult) {
        guard result == nil, phase == .idle else { return }
        result = r
        focus = r.root
        phase = .done
        if volume.kind == .network { stripStandIns() }
        onResultChanged?()
    }

    var isScanning: Bool { phase == .scanning }

    /// How far a scan has got, 0…1, when the amount to scan is known. That is only true for a
    /// whole local drive: a network share reports its server's entire pool, and a folder has no total.
    var scanFraction: Double? {
        guard isScanning else { return nil }
        if volume.total > 0, volume.kind != .network, volume.kind != .folder {
            let used = Double(max(1, volume.total - volume.realFree))
            return min(0.99, Double(progress.bytes) / used)
        }
        // Shares and folders have no total of their own, but the last scan is a good guide.
        if let basis = basisBytes, basis > 0 { return min(0.99, Double(progress.bytes) / Double(basis)) }
        return nil
    }

    /// "about 4 min left", once there's enough to go on.
    var scanETA: String? { ETA.text(started: startedAt, fraction: scanFraction ?? 0) }

    func start() {
        guard phase != .scanning else { return }
        basisBytes = ownScannedBytes
        paceNote = nil
        rateMark = nil
        expectedClass = nil
        let path = volume.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let cls = Hardware.expected(forPath: path)
            Task { @MainActor in self?.expectedClass = cls }
        }
        let context = DiskScanner.makeContext(for: volume)
        ctx = context
        progress = ScanProgress()
        recentPaths = []
        startedAt = Date()
        phase = .scanning
        collected = []
        onScanStateChanged?()

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] t in
            // The session can be dropped (drive unplugged) mid-scan; don't tick forever.
            guard self != nil else { t.invalidate(); return }
            let snap = context.snapshot()
            Task { @MainActor in self?.tick(snap) }
        }

        let v = volume
        // A plain GCD thread: the walk blocks until done, which would tie up a Swift concurrency thread.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = DiskScanner.run(volume: v, ctx: context)
            let cancelled = context.isCancelled
            Task { @MainActor in self?.finish(r, cancelled: cancelled) }
        }
    }

    private func tick(_ snap: ScanProgress) {
        progress = snap
        // Every 15 seconds, compare the listing rate with what this hardware usually manages.
        let now = Date()
        if let mark = rateMark {
            let dt = now.timeIntervalSince(mark.date)
            if dt >= 15 {
                let rate = Double(snap.files - mark.files) / dt
                paceNote = Pace.scanNote(name: volume.name, rate: rate, expected: expectedClass)
                rateMark = (now, snap.files)
            }
        } else {
            rateMark = (now, snap.files)
        }
        if !snap.path.isEmpty, snap.path != recentPaths.first {
            recentPaths.insert(snap.path, at: 0)
            if recentPaths.count > 6 { recentPaths.removeLast() }
        }
    }

    func cancel() { ctx?.cancel() }

    private func finish(_ scanned: ScanResult, cancelled: Bool) {
        timer?.invalidate()
        timer = nil
        ctx = nil
        defer { onScanStateChanged?() }
        if cancelled {
            phase = result == nil ? .idle : .done
            return
        }
        let r = scanned
        if volume.kind != .network { addHiddenSpace(to: r.root) }
        result = r
        if Finder.hasFullDiskAccess {
            UserDefaults.standard.set(r.date.timeIntervalSince1970, forKey: "fullAccessScan-" + volume.id)
        }
        focus = r.root
        phase = .done
        revision += 1
        onResultChanged?()      // network shares: the app fills in what else is on the server
        let v = volume
        Task.detached(priority: .utility) { ScanStore.save(r, for: v) }
    }

    /// Used space the file system reports but no walk can reach: snapshots, purgeable data,
    /// protected system files. Shown as its own entry so totals match Finder.
    private func addHiddenSpace(to root: FileNode) {
        guard volume.kind != .folder, volume.total > 0 else { return }
        let reallyUsed = volume.total - volume.realFree
        let gap = reallyUsed - root.size
        guard gap > max(500_000_000, volume.total / 200) else { return }
        let node = FileNode(name: "Hidden space", kind: .hiddenSpace, size: gap)
        node.parent = root
        root.children.append(node)
        root.children.sort { $0.size > $1.size }
        root.size += gap
    }

    /// What this share's own files add up to, without any stand-in entries.
    var ownScannedBytes: Int64? {
        guard let root = result?.root else { return nil }
        return root.children.reduce(Int64(0)) { $0 + ($1.kind == .hiddenSpace ? 0 : $1.size) }
    }

    /// A network share's map shows only what is inside that share. The server reports its whole
    /// storage pool as "used", but other shares and the server's own data don't belong on this map,
    /// so any stand-in entries (including ones saved by earlier versions) are removed.
    func stripStandIns() {
        guard let root = result?.root, root.children.contains(where: { $0.kind == .hiddenSpace }) else { return }
        if focus?.kind == .hiddenSpace { focus = root }
        root.children.removeAll { $0.kind == .hiddenSpace }
        var total: Int64 = 0
        for c in root.children { total += c.size }
        root.size = total
        root.children.sort { $0.size > $1.size }
        revision += 1
    }

    // MARK: navigation

    func drill(_ node: FileNode) {
        guard node.canDrill else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.86)) { focus = node }
    }

    func goUp() {
        guard let p = focus?.parent else { return }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.86)) { focus = p }
    }

    /// Jump to the folder containing a path (used by Largest Files).
    func show(path: String) {
        guard let root = result?.root, let rootPath = root.rootPath, path.hasPrefix(rootPath) else { return }
        var node = root
        let rel = path.dropFirst(rootPath.count)
        for part in rel.split(separator: "/") {
            guard let next = node.children.first(where: { $0.name == part && $0.isFolder }) else { break }
            node = next
        }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.86)) { focus = node }
    }

    // MARK: collector

    func isCollected(_ node: FileNode) -> Bool { collected.contains { $0 === node } }

    var collectedBytes: Int64 { collected.reduce(0) { $0 + $1.size } }

    func toggleCollect(_ node: FileNode) {
        guard node.isReal, node.parent != nil else { return }
        // Never queue macOS's own files for the Trash.
        if !isCollected(node) && SystemPaths.isProtected(node.path) { return }
        if let i = collected.firstIndex(where: { $0 === node }) {
            collected.remove(at: i)
            return
        }
        // Already covered by a collected parent folder?
        var up = node.parent
        while let u = up {
            if isCollected(u) { return }
            up = u.parent
        }
        // Collecting a folder replaces anything inside it that was collected on its own.
        collected.removeAll { item in
            var p = item.parent
            while let q = p { if q === node { return true }; p = q.parent }
            return false
        }
        collected.append(node)
    }

    func clearCollected() { collected = [] }

    /// Moves everything in the collector to the Trash (recoverable) and updates the map in place.
    func trashCollected() {
        var failures: [String] = []
        var trashed: [String] = []
        var noTrash: [FileNode] = []
        for node in collected {
            let path = node.path
            let url = URL(fileURLWithPath: path)
            do {
                try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                trashed.append(path)
                detach(node)
            } catch {
                let ns = error as NSError
                if ns.domain == NSCocoaErrorDomain && ns.code == NSFeatureUnsupportedError {
                    noTrash.append(node)       // the volume has no Trash (most network shares)
                } else {
                    failures.append("\(node.name): \(error.localizedDescription)")
                }
            }
        }
        collected = []
        if !noTrash.isEmpty {
            pendingDelete = noTrash
            onNeedsPermanentDelete?()
        }
        if !trashed.isEmpty {
            // Largest Files is a flat list of paths: drop anything that just went to the Trash.
            result?.largest.removeAll { f in
                trashed.contains { f.path == $0 || f.path.hasPrefix($0 + "/") }
            }
        }
        revision += 1
        if !failures.isEmpty {
            trashError = failures.prefix(5).joined(separator: "\n")
                + (failures.count > 5 ? "\n…and \(failures.count - 5) more" : "")
        }
        if let r = result {
            let v = volume
            Task.detached(priority: .utility) { ScanStore.save(r, for: v) }
        }
    }

    /// Erases the items that couldn't go to a Trash. Only ever called after the user confirms.
    /// Runs off the main thread (a big folder on a share can take a while), then updates the map.
    func deletePendingPermanently(then done: @escaping () -> Void) {
        let nodes = pendingDelete
        pendingDelete = []
        guard !nodes.isEmpty else { done(); return }
        let jobs = nodes.map { (node: $0, path: $0.path) }
        deleting = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var removed: [Int] = []
            var failures: [String] = []
            for (i, job) in jobs.enumerated() {
                if SystemPaths.isProtected(job.path) {
                    failures.append("\(job.node.name): part of macOS, not deleted")
                    continue
                }
                do {
                    try FileManager.default.removeItem(atPath: job.path)
                    removed.append(i)
                } catch {
                    failures.append("\(job.node.name): \(error.localizedDescription)")
                }
            }
            Task { @MainActor in
                guard let self else { return }
                let gone = removed.map { jobs[$0].path }
                for i in removed { self.detach(jobs[i].node) }
                if !gone.isEmpty {
                    self.result?.largest.removeAll { f in gone.contains { f.path == $0 || f.path.hasPrefix($0 + "/") } }
                }
                self.deleting = false
                self.revision += 1
                if !failures.isEmpty {
                    self.trashError = failures.prefix(5).joined(separator: "\n")
                        + (failures.count > 5 ? "\n…and \(failures.count - 5) more" : "")
                }
                if let r = self.result {
                    let v = self.volume
                    Task.detached(priority: .utility) { ScanStore.save(r, for: v) }
                }
                done()
            }
        }
    }

    func cancelPendingDelete() { pendingDelete = [] }

    private func detach(_ node: FileNode) {
        guard let parent = node.parent else { return }
        if let f = focus, f.ancestry.contains(where: { $0 === node }) { focus = parent }
        parent.children.removeAll { $0 === node }
        var up: FileNode? = parent
        while let u = up {
            u.size -= node.size
            u.fileCount -= node.fileCount
            u.children.sort { $0.size > $1.size }
            up = u.parent
        }
    }
}

// MARK: - App state

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var volumes: [Volume] = []
    @Published var selectedID: String?
    @Published private(set) var sessions: [String: ScanSession] = [:]

    /// How many files a folder held when its drive was last mapped; nil when no map reaches it.
    func fileCount(atPath path: String) -> Int? {
        var best: (depth: Int, count: Int)?
        for session in sessions.values {
            guard let root = session.result?.root else { continue }
            let base = root.path
            let prefix = base.hasSuffix("/") ? base : base + "/"
            guard path == base || path.hasPrefix(prefix) else { continue }
            var node = root
            var found = true
            if path != base {
                for name in path.dropFirst(prefix.count).split(separator: "/") {
                    guard let child = node.children.first(where: { $0.kind == .folder && $0.name == name }) else {
                        found = false
                        break
                    }
                    node = child
                }
            }
            if found, node.fileCount > 0, base.count > (best?.depth ?? -1) { best = (base.count, node.fileCount) }
        }
        return best?.count
    }

    /// What the main area shows: one drive's map, search results, or duplicates.
    enum Pane { case drive, search, duplicates, copy, proxies, integrity, driveTest, queue }
    @Published var pane: Pane = .drive
    /// Asks before erasing items on a volume that has no Trash.
    @Published var deletePrompt = false

    // Search across every scanned drive
    @Published var searchText = ""
    @Published var searchKind = 0                    // 0 all, 1 folders, 2 files
    @Published private(set) var searchResults: [SearchHit] = []
    @Published private(set) var searchTotal = 0
    @Published private(set) var searchBusy = false
    @Published private(set) var searchedFor = ""
    private var searchToken = 0
    @Published private(set) var searchProgress: Double = 0
    private var searchTimer: Timer?

    // Duplicates across every scanned drive
    enum DupPhase { case idle, running, done }
    @Published private(set) var dupPhase: DupPhase = .idle
    @Published private(set) var dupGroups: [DupGroup] = [] {
        didSet {
            var roots: [String: String] = [:]
            for (id, session) in sessions { roots[id] = session.volume.path }
            dupMatches = DuplicateFinder.folderMatches(dupGroups, rootPaths: roots)
        }
    }
    /// The same results, rolled up into the folders that hold the copies.
    @Published private(set) var dupMatches: [FolderMatch] = []
    @Published private(set) var dupProgress = DupProgress()
    @Published private(set) var dupVerifying = Set<Int>()
    /// Verify jobs that are queued or running: key → how far along (0…1).
    @Published private(set) var verifyFractions: [String: Double] = [:]
    @Published private(set) var verifyOverall: Double = 0
    private var verifyJobs: [VerifyJob] = []
    private var verifyTimer: Timer?
    private let verifyQueue = DispatchQueue(label: "com.midjulymedia.stowmap.verify", qos: .utility)
    @Published var toolError: String?
    private(set) var dupStarted: Date?
    /// Time-left text for each verify job that is under way.
    @Published private(set) var verifyETAs: [String: String] = [:]
    private var verifyStarted: [String: Date] = [:]
    /// A note for a verify job that is reading well under what its slowest drive usually manages.
    @Published private(set) var verifyNotes: [String: String] = [:]
    private var verifyExpected: [String: (name: String, cls: DeviceClass, avgFile: Int64)] = [:]
    private var verifyMarks: [String: (date: Date, bytes: Int64)] = [:]
    /// Leave macOS and app files out of the duplicate check. On by default.
    @Published private(set) var dupSkipSystem: Bool = UserDefaults.standard.object(forKey: "dupSkipSystem") as? Bool ?? true
    /// Folders the user chose to leave out of the duplicate check.
    @Published private(set) var dupIgnored: [String] = UserDefaults.standard.stringArray(forKey: "dupIgnoredFolders") ?? []
    /// nil = every scanned drive; otherwise the one drive to look within.
    @Published private(set) var dupExcluded: Set<String> = []   // drives unticked in the duplicates checklist
    private var dupScan: DuplicateScan?
    private var dupTimer: Timer?

    private var observers: [NSObjectProtocol] = []
    private var timer: Timer?
    private let foldersKey = "scanFolders"
    private var generation = 0     // bumps when the folder list changes; stale refreshes are dropped

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(NotificationCenter.default.addObserver(forName: .stowmapShowCopy, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.pane = .copy }
        })
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                let mounted = note.name == NSWorkspace.didMountNotification
                let unmounted = note.name == NSWorkspace.didUnmountNotification
                Task { @MainActor in
                    self?.refresh()
                    // Offload presets: a known card may have been plugged in.
                    if let url, mounted { OffloadAutomation.shared.volumeMounted(url) }
                    if let url, unmounted { OffloadAutomation.shared.volumeUnmounted(url) }
                }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        refresh()
    }

    var selected: ScanSession? { selectedID.flatMap { sessions[$0] } }

    private var folderPaths: [String] {
        get { UserDefaults.standard.stringArray(forKey: foldersKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: foldersKey) }
    }

    func refresh() {
        let folders = folderPaths
        let gen = generation
        Task.detached(priority: .userInitiated) { [weak self] in
            let list = AppModel.readVolumes() + folders.compactMap { AppModel.folderVolume($0) }
            await self?.apply(list, generation: gen)
        }
    }

    private func apply(_ list: [Volume], generation gen: Int) {
        // A refresh that started before a folder was added or removed would undo that change.
        guard gen == generation else { return }
        if list != volumes { volumes = list }
        for v in list {
            if let s = sessions[v.id] {
                if s.volume != v { s.volume = v }
            } else {
                sessions[v.id] = makeSession(v)
            }
        }
        // Forget drives that were unplugged (unless a scan is still unwinding).
        for (id, s) in sessions where !list.contains(where: { $0.id == id }) {
            s.cancel()
            sessions[id] = nil
        }
        if selectedID == nil || sessions[selectedID ?? ""] == nil {
            selectedID = list.first?.id
        }
    }

    private func makeSession(_ v: Volume) -> ScanSession {
        let s = ScanSession(volume: v)
        s.onResultChanged = { [weak self, weak s] in
            guard let self, let s else { return }
            self.rebalancePool(of: s.volume)
        }
        s.onScanStateChanged = { [weak self] in self?.advanceScanAll() }
        s.onNeedsPermanentDelete = { [weak self] in self?.deletePrompt = true }
        return s
    }

    // MARK: scan every drive

    /// Network shares waiting their turn in a "scan all": they run one at a time so a server
    /// isn't asked to list several shares at once.
    @Published private(set) var scanAllPending: [String] = []

    var scanningCount: Int { sessions.values.filter { $0.isScanning }.count }
    var anyScanned: Bool { sessions.values.contains { $0.result != nil } }

    /// Scans or rescans every drive in the sidebar. Local drives start together; network shares queue.
    func scanAll() {
        let drives = volumes.filter { $0.kind != .folder }
        for v in drives where v.kind != .network { sessions[v.id]?.start() }
        scanAllPending = drives.filter { $0.kind == .network }.map(\.id)
        advanceScanAll()
    }

    private func advanceScanAll() {
        defer { objectWillChange.send() }       // the sidebar's scan-all button reads live counts
        while !scanAllPending.isEmpty {
            if sessions.values.contains(where: { $0.volume.kind == .network && $0.isScanning }) { return }
            let next = scanAllPending.removeFirst()
            if let s = sessions[next] {
                s.start()
                return
            }
        }
    }

    func stopAllScans() {
        scanAllPending = []
        for s in sessions.values where s.isScanning { s.cancel() }
    }

    /// Keeps every network share's map to its own contents.
    private func rebalancePool(of volume: Volume) {
        guard volume.kind == .network else { return }
        for s in sessions.values where s.volume.kind == .network && s.result != nil && !s.isScanning {
            s.stripStandIns()
        }
    }

    /// Names of shares on the same server and pool that have not been scanned yet.
    func unscannedSiblings(of volume: Volume) -> [String] {
        guard let key = volume.poolKey else { return [] }
        return sessions.values
            .filter { $0.volume.poolKey == key && $0.volume.id != volume.id && $0.result == nil }
            .map { $0.volume.name }.sorted()
    }

    // MARK: search

    /// Every drive that has a map, newest scans included as they are.
    func scannedRoots() -> [TreeRoot] {
        sessions.values.compactMap { s -> TreeRoot? in
            guard let r = s.result else { return nil }
            return TreeRoot(id: s.volume.id, name: s.volume.name, root: r.root, date: r.date, fromCache: r.fromCache)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Files with one of these names on the mapped drives: name → where, which drive, how big.
    func filesNamed(_ names: Set<String>) -> [String: [(path: String, volume: String, size: Int64)]] {
        var out: [String: [(path: String, volume: String, size: Int64)]] = [:]
        guard !names.isEmpty else { return out }
        for r in scannedRoots() {
            var stack = [r.root]
            while let n = stack.popLast() {
                for c in n.children {
                    if c.kind == .folder { stack.append(c) }
                    else if c.kind == .file && names.contains(c.name) {
                        out[c.name, default: []].append((c.path, r.name, c.logical > 0 ? c.logical : c.size))
                    }
                }
            }
        }
        return out
    }

    var unscannedNames: [String] {
        sessions.values.filter { $0.result == nil }.map { $0.volume.name }.sorted()
    }

    func runSearch() {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        searchToken += 1
        guard !q.isEmpty else {
            searchResults = []; searchTotal = 0; searchedFor = ""; searchBusy = false
            return
        }
        let token = searchToken
        let roots = scannedRoots()
        let kind = searchKind
        let progress = WorkProgress()
        searchBusy = true
        searchProgress = 0
        searchTimer?.invalidate()
        searchTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            let f = progress.fraction
            Task { @MainActor in
                guard let self, self.searchToken == token, self.searchBusy else { return }
                self.searchProgress = f
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let out = TreeSearch.run(query: q, roots: roots, kind: kind, progress: progress)
            Task { @MainActor in self?.finishSearch(out, query: q, token: token) }
        }
    }

    private func finishSearch(_ out: SearchOutcome, query: String, token: Int) {
        guard token == searchToken else { return }      // a newer search replaced this one
        searchResults = out.hits
        searchTotal = out.total
        searchedFor = query
        searchBusy = false
        searchProgress = 1
        searchTimer?.invalidate()
        searchTimer = nil
    }

    func clearSearch() {
        searchText = ""
        runSearch()
        if pane == .search { pane = .drive }
    }

    /// Jump to a folder on its drive's map.
    func showOnMap(volumeID: String, folderPath: String) {
        guard let s = sessions[volumeID] else { return }
        selectedID = volumeID
        pane = .drive
        s.show(path: folderPath)
    }

    // MARK: duplicates

    /// The drives ticked in the checklist.
    func duplicateRoots() -> [TreeRoot] {
        scannedRoots().filter { !dupExcluded.contains($0.id) }
    }

    /// The one drive being checked, when only one is ticked.
    var dupScope: String? {
        let roots = duplicateRoots()
        return roots.count == 1 ? roots[0].id : nil
    }

    /// "across every drive you've scanned", "within Media", "across the 3 ticked drives".
    var dupWhere: String {
        let roots = duplicateRoots()
        if roots.count == 1 { return "within \(roots[0].name)" }
        if roots.count == scannedRoots().count { return "across every drive you've scanned" }
        return "across the \(roots.count) ticked drives"
    }

    /// "about 3 min left" for the duplicate check or the verify jobs, whichever is running.
    var dupETA: String? {
        if dupPhase == .running { return ETA.text(started: dupStarted, fraction: dupProgress.fraction) }
        return verifyETAs.values.sorted().first
    }

    var dupScopeName: String {
        let roots = duplicateRoots()
        if roots.count == 1 { return roots[0].name }
        return roots.count == scannedRoots().count ? "All drives" : "\(roots.count) drives"
    }

    /// Ticks or unticks a drive. Changing where to look throws away the previous results.
    /// The last ticked drive stays ticked.
    func toggleDupDrive(_ id: String) {
        guard dupPhase != .running else { return }
        if dupExcluded.contains(id) {
            dupExcluded.remove(id)
        } else {
            guard duplicateRoots().count > 1 else { return }
            dupExcluded.insert(id)
        }
        dupGroups = []
        dupPhase = .idle
    }

    /// From a drive's header: look for duplicates within that one drive.
    func openDuplicates(for volumeID: String) {
        pane = .duplicates
        guard dupPhase != .running else { return }
        let ids = Set(scannedRoots().map(\.id))
        guard ids.contains(volumeID) else { return }
        dupExcluded = ids.subtracting([volumeID])
        dupGroups = []
        dupPhase = .idle
        let mb = UserDefaults.standard.object(forKey: "dupMinMB") as? Int ?? 10
        findDuplicates(minSize: Int64(mb) * 1_000_000)
    }

    /// The shared queue that schedules duplicate searches alongside copies and checks.
    weak var queue: TransferModel?
    private var dupJobID: UUID?

    /// Lines the search up in the shared queue; it starts at once unless another search is running.
    func findDuplicates(minSize: Int64) {
        guard let queue else { runDuplicates(minSize: minSize, job: nil); return }
        queue.enqueueDuplicates(minSize: minSize, scope: dupScopeName)
    }

    /// Called by the queue when this search's turn comes.
    func runDuplicates(_ job: QueueJob) { runDuplicates(minSize: job.minSize, job: job.id) }

    private func runDuplicates(minSize: Int64, job: UUID?) {
        guard dupPhase != .running else { return }
        dupJobID = job
        let roots = duplicateRoots()
        let filter = DupFilter(skipSystem: dupSkipSystem, ignored: dupIgnored)
        let scan = DuplicateScan()
        dupScan = scan
        dupGroups = []
        dupProgress = DupProgress()
        dupStarted = Date()
        dupPhase = .running
        dupTimer?.invalidate()
        dupTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            let p = scan.snapshot()
            Task { @MainActor in
                guard let self else { return }
                self.dupProgress = p
                if let id = self.dupJobID {
                    let stage = p.total > 0 ? "Comparing files" : "Reading maps"
                    let line = ["\(stage)  \(Fmt.pct(p.fraction))", self.dupETA].compactMap { $0 }.joined(separator: "  ·  ")
                    self.queue?.externalProgress(id, fraction: p.fraction, bytes: 0, line: line, speed: 0, eta: self.dupETA, paused: false)
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let groups = DuplicateFinder.run(roots: roots, minSize: minSize, filter: filter, scan: scan)
            let cancelled = scan.isCancelled
            Task { @MainActor in self?.finishDuplicates(groups, cancelled: cancelled) }
        }
    }

    func cancelDuplicates() { dupScan?.cancel() }

    // MARK: duplicate filters

    func setSkipSystem(_ on: Bool) {
        guard dupPhase != .running, on != dupSkipSystem else { return }
        dupSkipSystem = on
        UserDefaults.standard.set(on, forKey: "dupSkipSystem")
        if on { pruneDuplicates() } else { resetDuplicates() }     // widening needs a fresh check
    }

    /// Leave a folder out of this and future duplicate checks.
    func ignoreDuplicateFolder(_ path: String) {
        guard !dupIgnored.contains(path) else { return }
        dupIgnored.append(path)
        dupIgnored.sort()
        UserDefaults.standard.set(dupIgnored, forKey: "dupIgnoredFolders")
        pruneDuplicates()
    }

    func stopIgnoring(_ path: String) {
        dupIgnored.removeAll { $0 == path }
        UserDefaults.standard.set(dupIgnored, forKey: "dupIgnoredFolders")
        if dupPhase == .done { resetDuplicates() }
    }

    func chooseFolderToIgnore() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.showsHiddenFiles = true
        panel.prompt = "Ignore"
        panel.message = "Choose folders to leave out of duplicate checks"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { ignoreDuplicateFolder(url.standardizedFileURL.path) }
    }

    /// Applies the current filters to results already on screen.
    private func pruneDuplicates() {
        guard dupPhase == .done else { return }
        let filter = DupFilter(skipSystem: dupSkipSystem, ignored: dupIgnored)
        dupGroups = dupGroups.compactMap { g in
            var g = g
            g.items.removeAll { filter.excludes($0.folder) }
            return g.items.count > 1 ? g : nil
        }
    }

    private func resetDuplicates() {
        guard dupPhase != .running else { return }
        dupGroups = []
        dupPhase = .idle
    }

    private func finishDuplicates(_ groups: [DupGroup], cancelled: Bool) {
        dupTimer?.invalidate()
        dupTimer = nil
        dupScan = nil
        dupGroups = cancelled ? [] : groups
        dupPhase = cancelled ? .idle : .done
        if let id = dupJobID {
            let wasted = groups.reduce(Int64(0)) { $0 + $1.wasted }
            let summary = cancelled ? "Stopped" : (groups.isEmpty ? "None found" : "\(Fmt.bytes(wasted)) to free in \(Fmt.count(dupMatches.count)) folders")
            queue?.externalFinished(id, state: cancelled ? .stopped : .done, summary: summary)
            dupJobID = nil
        }
    }

    // MARK: verification (full read, one job at a time so a network share isn't flooded)

    private func startVerify(key: String, groupIDs: [Int]) {
        guard verifyFractions[key] == nil else { return }
        var items: [VerifyJob.Item] = []
        var bytes: Int64 = 0
        for gid in groupIDs {
            guard let g = dupGroup(gid), g.state == .sampled || g.state == .unreadable,
                  !dupVerifying.contains(gid) else { continue }
            items.append(VerifyJob.Item(groupID: gid, paths: g.items.map(\.path)))
            bytes += g.size * Int64(g.items.count)
            dupVerifying.insert(gid)
        }
        guard !items.isEmpty else { return }
        let job = VerifyJob(key: key, items: items, totalBytes: bytes)
        verifyJobs.append(job)
        // Work out, off the main thread, what the slowest drive involved should manage.
        let samplePaths = Array(Set(items.flatMap { $0.paths }.map { ($0 as NSString).deletingLastPathComponent })).prefix(12)
        let avgFile = bytes / Int64(max(1, items.reduce(0) { $0 + $1.paths.count }))
        DispatchQueue.global(qos: .utility).async { [weak self] in
            var slowest: (name: String, cls: DeviceClass)?
            for p in samplePaths {
                guard let c = Hardware.expected(forPath: p) else { continue }
                if slowest == nil || c.mbps < slowest!.cls.mbps {
                    let vol = (try? URL(fileURLWithPath: p).resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "The drive"
                    slowest = (vol, c)
                }
            }
            guard let found = slowest else { return }
            Task { @MainActor in self?.verifyExpected[key] = (found.name, found.cls, avgFile) }
        }
        verifyFractions[key] = 0
        if verifyTimer == nil {
            verifyTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.pollVerify() }
            }
        }
        verifyQueue.async { [weak self] in
            for item in job.items {
                if job.isCancelled { break }
                let same = DuplicateFinder.identical(item.paths, job: job)
                let stopped = job.isCancelled
                Task { @MainActor in self?.finishVerify(item.groupID, same, stopped: stopped) }
            }
            Task { @MainActor in self?.finishJob(job) }
        }
    }

    private func pollVerify() {
        var done: Int64 = 0, total: Int64 = 0
        for job in verifyJobs {
            let f = job.progress.fraction
            if f > 0, verifyStarted[job.key] == nil { verifyStarted[job.key] = Date() }
            verifyETAs[job.key] = ETA.text(started: verifyStarted[job.key], fraction: f)
            verifyFractions[job.key] = f
            let c = job.progress.counts
            done += c.done
            total += c.total
            // Every 20 seconds, compare the read rate with what that drive usually manages.
            let now = Date()
            if let mark = verifyMarks[job.key] {
                let dt = now.timeIntervalSince(mark.date)
                if dt >= 20 {
                    let mbps = Double(c.done - mark.bytes) / dt / 1_000_000
                    if let e = verifyExpected[job.key] {
                        verifyNotes[job.key] = Pace.transferNote(name: e.name, verb: "reading", mbps: mbps,
                                                                 expected: e.cls, averageFileBytes: e.avgFile)
                    }
                    verifyMarks[job.key] = (now, c.done)
                }
            } else if c.done > 0 {
                verifyMarks[job.key] = (now, c.done)
            }
        }
        verifyOverall = total > 0 ? Double(done) / Double(total) : 0
    }

    private func finishVerify(_ id: Int, _ same: Bool?, stopped: Bool) {
        dupVerifying.remove(id)
        guard !stopped, let i = dupGroups.firstIndex(where: { $0.id == id }) else { return }
        switch same {
        case .some(true): dupGroups[i].state = .identical
        case .some(false): dupGroups[i].state = .different
        case .none: dupGroups[i].state = .unreadable
        }
    }

    private func finishJob(_ job: VerifyJob) {
        for item in job.items { dupVerifying.remove(item.groupID) }
        verifyJobs.removeAll { $0 === job }
        verifyFractions[job.key] = nil
        verifyETAs[job.key] = nil
        verifyNotes[job.key] = nil
        verifyExpected[job.key] = nil
        verifyMarks[job.key] = nil
        verifyStarted[job.key] = nil
        if verifyJobs.isEmpty {
            verifyTimer?.invalidate()
            verifyTimer = nil
            verifyOverall = 0
        }
    }

    /// Reads every copy in one set from start to end and compares them.
    func verifyGroup(_ id: Int) { startVerify(key: "group-\(id)", groupIDs: [id]) }

    /// Reads every copy in a folder match from start to end.
    func verifyMatch(_ match: FolderMatch) { startVerify(key: match.id, groupIDs: match.groupIDs) }

    func cancelVerify(_ key: String) {
        verifyJobs.first { $0.key == key }?.cancel()
    }

    var isVerifying: Bool { !verifyJobs.isEmpty }

    func dupGroup(_ id: Int) -> DupGroup? {
        // Group ids are their positions until a trash pass removes some; fall back to a search.
        if id < dupGroups.count, dupGroups[id].id == id { return dupGroups[id] }
        return dupGroups.first { $0.id == id }
    }

    /// Adds every copy that sits under one side of a folder match to the Collector, always
    /// leaving at least one copy of each file somewhere.
    func collectSide(_ match: FolderMatch, side: Int) {
        for gid in match.groupIDs {
            guard let g = dupGroup(gid), g.state != .different else { continue }
            var remaining = g.items.filter { !isCollected($0.node, in: $0.volumeID) }.count
            for item in g.items where match.side[item.id] == side && remaining > 1 {
                guard let session = sessions[item.volumeID], !session.isCollected(item.node) else { continue }
                session.toggleCollect(item.node)
                if session.isCollected(item.node) { remaining -= 1 }
            }
        }
        objectWillChange.send()
    }

    /// How many copies under one side of a match are in the Collector.
    func sideCollected(_ match: FolderMatch, side: Int) -> (collected: Int, total: Int) {
        var collected = 0, total = 0
        for gid in match.groupIDs {
            guard let g = dupGroup(gid) else { continue }
            for item in g.items where match.side[item.id] == side {
                total += 1
                if isCollected(item.node, in: item.volumeID) { collected += 1 }
            }
        }
        return (collected, total)
    }

    // MARK: collector, across drives

    func isCollected(_ node: FileNode, in volumeID: String) -> Bool {
        sessions[volumeID]?.isCollected(node) ?? false
    }

    func toggleCollect(_ node: FileNode, in volumeID: String) {
        sessions[volumeID]?.toggleCollect(node)
        objectWillChange.send()
    }

    var collectedCount: Int { sessions.values.reduce(0) { $0 + $1.collected.count } }
    var collectedBytes: Int64 { sessions.values.reduce(Int64(0)) { $0 + $1.collectedBytes } }

    func clearAllCollected() {
        for s in sessions.values { s.clearCollected() }
        objectWillChange.send()
    }

    /// Moves every collected item on every drive to the Trash, then drops what's gone from the lists.
    func trashAllCollected() {
        var errors: [String] = []
        for s in sessions.values where !s.collected.isEmpty {
            s.trashCollected()
            if let e = s.trashError { errors.append(e); s.trashError = nil }
        }
        let fm = FileManager.default
        dupGroups = dupGroups.compactMap { g in
            var g = g
            g.items.removeAll { !fm.fileExists(atPath: $0.path) }
            return g.items.count > 1 ? g : nil
        }
        searchResults.removeAll { !fm.fileExists(atPath: $0.node.path) }
        if !errors.isEmpty { toolError = errors.joined(separator: "\n") }
    }

    // MARK: permanent delete (volumes without a Trash)

    var pendingDeleteNodes: [FileNode] { sessions.values.flatMap { $0.pendingDelete } }
    var pendingDeleteBytes: Int64 { pendingDeleteNodes.reduce(Int64(0)) { $0 + $1.size } }
    var pendingDeleteVolumes: String {
        sessions.values.filter { !$0.pendingDelete.isEmpty }.map { $0.volume.name }.sorted().joined(separator: ", ")
    }

    func confirmPermanentDelete() {
        for s in sessions.values where !s.pendingDelete.isEmpty {
            s.deletePendingPermanently { [weak self] in self?.afterRemoval() }
        }
    }

    func cancelPermanentDelete() {
        for s in sessions.values { s.cancelPendingDelete() }
    }

    /// Drops anything that no longer exists from the duplicate and search lists.
    private func afterRemoval() {
        let fm = FileManager.default
        dupGroups = dupGroups.compactMap { g in
            var g = g
            g.items.removeAll { !fm.fileExists(atPath: $0.path) }
            return g.items.count > 1 ? g : nil
        }
        searchResults.removeAll { !fm.fileExists(atPath: $0.node.path) }
    }

    func addFolder(_ url: URL) {
        let path = url.standardizedFileURL.path
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return }
        if let existing = volumes.first(where: { $0.path == path }) {
            selectedID = existing.id
            return
        }
        var paths = folderPaths
        if !paths.contains(path) { paths.append(path) }
        folderPaths = paths
        generation += 1
        if let v = AppModel.folderVolume(path) {
            volumes.append(v)
            let s = makeSession(v)
            sessions[v.id] = s
            selectedID = v.id
            s.start()
        }
    }

    func removeFolder(_ v: Volume) {
        guard v.kind == .folder else { return }
        folderPaths = folderPaths.filter { $0 != v.path }
        generation += 1
        ScanStore.remove(for: v)
        refresh()
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.prompt = "Scan"
        panel.message = "Choose a folder to map"
        if panel.runModal() == .OK, let url = panel.url { addFolder(url) }
    }

    // MARK: volume discovery (off the main thread: a sleeping NAS can stall statfs)

    nonisolated private static func folderVolume(_ path: String) -> Volume? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let name = FileManager.default.displayName(atPath: path)
        return Volume(name: name, path: path, kind: .folder)
    }

    /// "//user@nas.local/Media" or "nas.local:/volume1/Media" → "nas.local"
    nonisolated private static func serverHost(for path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let from: String = withUnsafePointer(to: &fs.f_mntfromname) { tuple in
            tuple.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: tuple.pointee)) {
                String(cString: $0)
            }
        }
        var host: Substring
        if from.hasPrefix("//") {
            host = from.dropFirst(2).prefix { $0 != "/" }
            if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
        } else if let colon = from.range(of: ":/") {
            host = from[..<colon.lowerBound]
        } else {
            return nil
        }
        return host.isEmpty ? nil : host.lowercased()
    }

    nonisolated private static func readVolumes() -> [Volume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeIsInternalKey, .volumeIsLocalKey, .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
            .volumeUUIDStringKey, .volumeLocalizedFormatDescriptionKey, .volumeIsBrowsableKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                          options: [.skipHiddenVolumes]) ?? []
        var out: [Volume] = []
        for url in urls {
            guard let rv = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if rv.volumeIsBrowsable == false { continue }
            let total = Int64(rv.volumeTotalCapacity ?? 0)
            guard total > 0 else { continue }
            let realFree = Int64(rv.volumeAvailableCapacity ?? 0)
            let important = rv.volumeAvailableCapacityForImportantUsage ?? 0
            let path = url.path
            let kind: Volume.Kind
            if path == "/" { kind = .boot }
            else if rv.volumeIsLocal == false { kind = .network }
            else if rv.volumeIsInternal == true { kind = .internalDrive }
            else { kind = .external }
            let server = kind == .network ? serverHost(for: path) : nil
            out.append(Volume(name: rv.volumeName ?? url.lastPathComponent, path: path, kind: kind,
                              total: total, free: max(realFree, important), realFree: realFree,
                              format: rv.volumeLocalizedFormatDescription ?? "", uuid: rv.volumeUUIDString, server: server))
        }
        return out.sorted { ($0.kind.rawValue, $0.name) < ($1.kind.rawValue, $1.name) }
    }
}

// MARK: - Finder shortcuts

enum Finder {
    static func open(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Folders open in a Finder window; files are revealed in their folder.
    static func show(_ node: FileNode) {
        if node.kind == .file { reveal(node.path) } else { open(node.path) }
    }

    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    static func quickLook(_ path: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        p.arguments = ["-p", path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }

    static func openTerminal(_ path: String) {
        let term = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: term,
                                configuration: NSWorkspace.OpenConfiguration())
    }

    /// Whether macOS is letting this copy of the app read protected folders right now.
    /// (The switch in Settings can be on and still not apply after an update.)
    static var hasFullDiskAccess: Bool {
        let probes = [NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
                      "/Library/Application Support/com.apple.TCC/TCC.db"]
        for path in probes {
            let fd = Darwin.open(path, O_RDONLY)
            if fd >= 0 { Darwin.close(fd); return true }
        }
        return false
    }

    static func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }
}
