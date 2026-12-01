import Foundation

/// Checks every file under one or more folders. Blocking: call `run` from a background thread.
final class IntegrityScan: @unchecked Sendable {
    enum Phase: Sendable { case listing, checking, finished, stopped }

    struct Current: Sendable {
        var name = ""
        var size: Int64 = 0
        var done: Int64 = 0
        var activity = ""
        var format = ""
    }

    struct Snapshot: Sendable {
        var phase: Phase = .listing
        var listed = 0
        var lists = 0                     // checksum lists found
        var covered = 0                   // files a list covers
        var filesTotal = 0
        var filesDone = 0
        var bytesTotal: Int64 = 0
        var bytesDone: Int64 = 0          // finished files plus progress through the ones in hand
        var current: [Current] = []
        var counts: [IntegrityVerdict: Int] = [:]
        var paused = false
        var workers = 1
        var started = Date()
        var finished: Date?
        var fraction: Double { bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : (phase == .finished ? 1 : 0) }
    }

    let meter = IOMeter()
    let options: CheckOptions
    private let lock = NSCondition()
    private var snap = Snapshot()
    private var results: [IntegrityItem] = []
    private var cancelled = false
    private var paused = false
    private var progress: [CheckProgress] = []
    private var sizesInHand: [Int64] = []
    private var finishedBytes: Int64 = 0

    init(options: CheckOptions) { self.options = options }

    func snapshot() -> Snapshot {
        lock.lock()
        var s = snap
        var partial: Int64 = 0
        for (i, p) in progress.enumerated() where i < s.current.count {
            let st = p.state
            s.current[i].done = min(st.done, s.current[i].size)
            if !st.activity.isEmpty { s.current[i].activity = st.activity }
            if !st.format.isEmpty { s.current[i].format = st.format }
            partial += s.current[i].done
        }
        s.bytesDone = min(s.bytesTotal, finishedBytes + partial)
        lock.unlock()
        return s
    }

    /// Results added since `index`.
    func results(from index: Int) -> [IntegrityItem] {
        lock.lock(); defer { lock.unlock() }
        return index < results.count ? Array(results[index...]) : []
    }

    func cancel() { lock.lock(); cancelled = true; paused = false; snap.paused = false; lock.broadcast(); lock.unlock() }
    func pause() { lock.lock(); paused = true; snap.paused = true; lock.unlock() }
    func resume() { lock.lock(); paused = false; snap.paused = false; lock.broadcast(); lock.unlock() }

    /// Waits while paused; false once stopped.
    func keepGoing() -> Bool {
        lock.lock()
        while paused && !cancelled { lock.wait() }
        let go = !cancelled
        lock.unlock()
        return go
    }

    func run(roots: [String]) {
        lock.lock(); snap.started = Date(); snap.phase = .listing; lock.unlock()

        // 1. List everything, in parallel per folder level (fast on network shares).
        var files: [(path: String, rel: String, size: Int64)] = []
        var lists: [String] = []
        let listing = TransferOptions(includeHidden: true, skipClutter: true)
        for root in roots {
            guard keepGoing() else { break }
            let base = (root as NSString).lastPathComponent
            let plan = TransferPlanner.contents(of: root, options: listing, keepGoing: { self.keepGoing() }) { n in
                self.lock.lock(); self.snap.listed = files.count + n; self.lock.unlock()
            }
            for e in plan.entries where e.kind == .file {
                files.append((e.source, roots.count > 1 ? base + "/" + e.rel : e.rel, e.size))
                if Manifests.isList(e.source) { lists.append(e.source) }
            }
        }
        // Lists sitting just above the folder (a card's MHL next to it) count too.
        for root in roots {
            let parent = (root as NSString).deletingLastPathComponent
            if let names = try? FileManager.default.contentsOfDirectory(atPath: parent) {
                for n in names where Manifests.isList(n) { lists.append((parent as NSString).appendingPathComponent(n)) }
            }
            let asc = (root as NSString).appendingPathComponent("ascmhl")
            if let names = try? FileManager.default.contentsOfDirectory(atPath: asc) {
                for n in names where Manifests.isList(n) {
                    let p = (asc as NSString).appendingPathComponent(n)
                    if !lists.contains(p) { lists.append(p) }
                }
            }
        }
        let manifest = Manifests.load(lists)
        files.sort { $0.rel.localizedStandardCompare($1.rel) == .orderedAscending }
        let covered = files.filter { manifest[($0.path as NSString).standardizingPath] != nil }.count

        // 2. How many files at once: one on spinning disks and network shares (they slow down when
        // asked for two things at once), more on SSDs, where the processor becomes the limit.
        let fast = roots.allSatisfy { (Hardware.expected(forPath: $0)?.mbps ?? 0) >= 300 }
        let workers = fast ? max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 2)) : 1

        lock.lock()
        snap.phase = .checking
        snap.filesTotal = files.count
        snap.bytesTotal = files.reduce(0) { $0 + $1.size }
        snap.lists = Set(manifest.values.map(\.source)).count
        snap.covered = covered
        snap.workers = workers
        snap.current = Array(repeating: Current(), count: workers)
        progress = (0..<workers).map { _ in CheckProgress() }
        sizesInHand = Array(repeating: 0, count: workers)
        lock.unlock()

        // 3. Check them.
        var next = 0
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            while true {
                guard self.keepGoing() else { return }
                self.lock.lock()
                guard next < files.count else { self.lock.unlock(); return }
                let index = next
                next += 1
                let f = files[index]
                let p = CheckProgress()
                self.progress[w] = p
                self.snap.current[w] = Current(name: (f.path as NSString).lastPathComponent, size: f.size, activity: "Opening")
                self.lock.unlock()

                let finding = IntegrityChecker.check(path: f.path, manifest: manifest[(f.path as NSString).standardizingPath],
                                                     options: self.options, meter: self.meter, progress: p,
                                                     keepGoing: { self.keepGoing() })
                self.lock.lock()
                if !self.cancelled || finding.verdict >= .suspect {
                    self.results.append(IntegrityItem(id: index, path: f.path, rel: f.rel, size: f.size, finding: finding))
                    self.snap.counts[finding.verdict, default: 0] += 1
                    self.snap.filesDone += 1
                    self.finishedBytes += f.size
                }
                self.progress[w] = CheckProgress()
                self.snap.current[w] = Current()
                self.lock.unlock()
            }
        }

        lock.lock()
        snap.phase = cancelled ? .stopped : .finished
        snap.finished = Date()
        snap.current = []
        progress = []
        lock.unlock()
    }
}

// MARK: - Other copies of a damaged file

enum CopyHunt {
    /// Files under the backup folders with the same name as one of `names`. Name → paths.
    static func backups(_ folders: [String], names: Set<String>, keepGoing: @escaping () -> Bool) -> [String: [String]] {
        var found: [String: [String]] = [:]
        let opts = TransferOptions(includeHidden: true, skipClutter: true)
        for folder in folders {
            let plan = TransferPlanner.contents(of: folder, options: opts, keepGoing: keepGoing)
            for e in plan.entries where e.kind == .file {
                let n = (e.source as NSString).lastPathComponent
                if names.contains(n) { found[n, default: []].append(e.source) }
            }
        }
        return found
    }

    /// Compares two files byte for byte. Differences are counted in 1 MB blocks.
    static func compare(_ a: String, _ b: String, keepGoing: () -> Bool) -> (same: Bool, text: String) {
        guard let ra = TimedReader(a, meter: nil), let rb = TimedReader(b, meter: nil) else { return (false, "couldn't be compared") }
        let block = 1 << 20
        let window = 8 << 20
        let pa = UnsafeMutableRawPointer.allocate(byteCount: window, alignment: 16384)
        let pb = UnsafeMutableRawPointer.allocate(byteCount: window, alignment: 16384)
        defer { pa.deallocate(); pb.deallocate() }
        let common = min(ra.size, rb.size)
        var off: Int64 = 0
        var places = 0
        var differing: Int64 = 0
        var inPlace = false
        var unreadable = false
        while off < common && keepGoing() {
            let want = Int(min(Int64(window), common - off))
            guard let na = try? ra.read(into: pa, at: off, count: want),
                  let nb = try? rb.read(into: pb, at: off, count: want), na == want, nb == want else { unreadable = true; break }
            var k = 0
            while k < want {
                let n = min(block, want - k)
                if memcmp(pa + k, pb + k, n) != 0 {
                    differing += Int64(n)
                    if !inPlace { places += 1; inPlace = true }
                } else {
                    inPlace = false
                }
                k += n
            }
            off += Int64(want)
        }
        if unreadable { return (false, "couldn't be read in full for comparison") }
        let sizeNote = ra.size == rb.size ? "" : (rb.size < ra.size ? ", and is \(Fmt.bytes(ra.size - rb.size)) shorter" : ", and is \(Fmt.bytes(rb.size - ra.size)) longer")
        if places == 0 && ra.size == rb.size { return (true, "identical to the damaged file") }
        if places == 0 { return (false, "matches it as far as it goes\(sizeNote)") }
        return (false, "differs from the damaged file in \(places) place\(places == 1 ? "" : "s") (\(Fmt.bytes(differing)))\(sizeNote)")
    }

    struct RestoreError: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// Puts a clean copy at the damaged file's path, so editing apps find it where they left it.
    /// The damaged file is kept beside it as "Name (damaged).ext". Returns that path.
    static func restore(clean: String, over damaged: String) throws -> String {
        let fm = FileManager.default
        let folder = (damaged as NSString).deletingLastPathComponent
        let name = (damaged as NSString).lastPathComponent
        let temp = (folder as NSString).appendingPathComponent(".\(name).stowmap-restore")
        try? fm.removeItem(atPath: temp)
        // Copy, then read the copy back from the disk and compare checksums before touching anything.
        guard let source = FileHasher.hashFile(clean, kind: .xxh64) else {
            throw RestoreError(text: "The clean copy couldn't be read.")
        }
        do {
            try fm.copyItem(atPath: clean, toPath: temp)
        } catch {
            throw RestoreError(text: "Couldn't copy it into place: \(error.localizedDescription)")
        }
        guard FileHasher.hashFile(temp, kind: .xxh64) == source else {
            try? fm.removeItem(atPath: temp)
            throw RestoreError(text: "The copy didn't verify, so nothing was changed.")
        }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var keep = (folder as NSString).appendingPathComponent(ext.isEmpty ? "\(stem) (damaged)" : "\(stem) (damaged).\(ext)")
        var n = 2
        while fm.fileExists(atPath: keep) {
            keep = (folder as NSString).appendingPathComponent(ext.isEmpty ? "\(stem) (damaged \(n))" : "\(stem) (damaged \(n)).\(ext)")
            n += 1
        }
        do {
            try fm.moveItem(atPath: damaged, toPath: keep)
        } catch {
            try? fm.removeItem(atPath: temp)
            throw RestoreError(text: "Couldn't set the damaged file aside: \(error.localizedDescription)")
        }
        do {
            try fm.moveItem(atPath: temp, toPath: damaged)
        } catch {
            try? fm.moveItem(atPath: keep, toPath: damaged)
            try? fm.removeItem(atPath: temp)
            throw RestoreError(text: "Couldn't put the clean copy in place: \(error.localizedDescription)")
        }
        return keep
    }
}
