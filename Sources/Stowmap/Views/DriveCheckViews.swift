import SwiftUI
import AppKit

// "Test Drive" sheet: speed (big file + small files), what it means for media work, and health.
// Opened from a drive's right-click menu in the sidebar or the button in its header.

// MARK: - Presentation

/// Main thread only.
final class DriveCheckCenter: ObservableObject {
    static let shared = DriveCheckCenter()
    @Published var volume: Volume?

    func open(_ v: Volume) { volume = v }
}

/// Attach once to the window's root view.
struct DriveCheckPresenter: ViewModifier {
    @ObservedObject private var center = DriveCheckCenter.shared

    func body(content: Content) -> some View {
        content.sheet(item: $center.volume) { v in
            DriveCheckSheet(volume: v)
        }
    }
}

extension View {
    func driveCheckSheet() -> some View { modifier(DriveCheckPresenter()) }
}

// MARK: - Model

/// Main thread only; work runs on background queues and comes back with DispatchQueue.main.
final class DriveCheckModel: ObservableObject {
    enum State: Equatable { case ready, running, stopping, done, stopped }

    let volume: Volume
    @Published var sizeGB = 4
    @Published private(set) var state: State = .ready
    @Published private(set) var health: DriveHealth?
    @Published private(set) var place: DriveTestPlace = .missing
    @Published private(set) var freeBytes: Int64 = 0
    @Published private(set) var progress = DriveTestProgress()
    @Published private(set) var speed: Double = 0            // MB/s, or files a second in the small-file stages
    @Published private(set) var graph: [Double] = []
    @Published private(set) var outcome: DriveSpeedOutcome?
    @Published private(set) var expected: DeviceClass?
    @Published private(set) var history: [DriveTestRecord] = []     // this drive, newest first
    @Published private(set) var dropNote: String?

    private var test: DriveSpeedTest?
    private var timer: Timer?
    private var lastStage: DriveTestStage = .preparing
    private var lastBytes: Int64 = 0
    private var lastFiles = 0
    private var lastTime: TimeInterval = 0

    private static let saveQueue = DispatchQueue(label: "stowmap.drivetests.save", qos: .utility)

    init(volume: Volume) {
        self.volume = volume
        load()
    }

    var isBusy: Bool { state == .running || state == .stopping }
    var healthLoaded: Bool { health != nil }

    func load() {
        place = DriveFS.testPlace(volumePath: volume.path, isBoot: volume.kind == .boot)
        if case .folder(let root) = place { freeBytes = DriveFS.freeBytes(root) }
        let path = volume.path
        let key = DriveTestHistory.key(for: volume)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let h = DriveHealthProbe.probe(path: path)
            let e = Hardware.expected(forPath: path)
            let hist = DriveTestHistory.records(for: key, in: DriveTestHistory.load())
            DispatchQueue.main.async { self?.loaded(h, e, hist) }
        }
    }

    private func loaded(_ h: DriveHealth, _ e: DeviceClass?, _ hist: [DriveTestRecord]) {
        health = h
        expected = e
        if history.isEmpty { history = hist }
    }

    /// Bytes the big-file test will use with the size picked, or nil when there isn't room.
    var plannedBytes: Int64? {
        DriveSpeedTest.plannedBytes(chosen: Int64(sizeGB) * 1_000_000_000, free: freeBytes)
    }

    var smallFits: Bool { DriveSpeedTest.smallFits(free: freeBytes) }

    var canStart: Bool {
        guard case .folder = place, !isBusy else { return false }
        return plannedBytes != nil || smallFits
    }

    /// Why the speed test can't run, in one sentence; nil when it can.
    var blockedReason: String? {
        switch place {
        case .readOnly:
            return "This drive is read-only, so Stowmap can't write a test file. Health is still checked below."
        case .noPermission:
            return "Stowmap isn't allowed to write to this drive, so only its health was checked."
        case .missing:
            return "This drive isn't available right now."
        case .folder:
            if plannedBytes == nil && !smallFits {
                return "There isn't enough free space for a speed test. It needs at least 1 GB free on top of the test file."
            }
            return nil
        }
    }

    func start() {
        guard canStart, case .folder(let root) = place else { return }
        let bytes = plannedBytes ?? 0
        let small = smallFits ? DriveSpeedTest.smallDefaultCount : 0
        let t = DriveSpeedTest(root: root, bytes: bytes, smallCount: small)
        test = t
        state = .running
        graph = []
        speed = 0
        outcome = nil
        dropNote = nil
        progress = DriveTestProgress()
        lastStage = .preparing
        lastBytes = 0
        lastFiles = 0
        lastTime = ProcessInfo.processInfo.systemUptime
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let out = t.run()
            DispatchQueue.main.async { self?.finished(out) }
        }
    }

    /// Stops the test; the engine removes its files before it returns.
    func stop() {
        guard state == .running else { return }
        state = .stopping
        test?.cancel()
    }

    private func tick() {
        guard let t = test else { return }
        let p = t.progress()
        let now = ProcessInfo.processInfo.systemUptime
        defer { progress = p }
        if p.stage != lastStage {
            lastStage = p.stage
            lastBytes = p.bytesDone
            lastFiles = p.filesDone
            lastTime = now
            if p.stage == .smallWriting || p.stage == .smallReading { speed = 0 }
            return
        }
        let dt = now - lastTime
        guard dt > 0.05 else { return }
        switch p.stage {
        case .writing, .reading:
            let v = max(0, Double(p.bytesDone - lastBytes) / dt / 1_000_000)
            speed = v
            graph.append(v)
            if graph.count > 480 {
                var half: [Double] = []
                var i = 0
                while i + 1 < graph.count { half.append((graph[i] + graph[i + 1]) / 2); i += 2 }
                graph = half
            }
        case .smallWriting, .smallReading:
            speed = max(0, Double(p.filesDone - lastFiles) / dt)
        default:
            break
        }
        lastBytes = p.bytesDone
        lastFiles = p.filesDone
        lastTime = now
    }

    private func finished(_ out: DriveSpeedOutcome) {
        timer?.invalidate()
        timer = nil
        test = nil
        outcome = out
        if case .folder(let root) = place { freeBytes = DriveFS.freeBytes(root) }
        if out.cancelled { state = .stopped; return }
        state = .done
        guard out.writeMBps != nil || out.readMBps != nil || out.smallWritePerSecond != nil else { return }
        let rec = DriveTestRecord(date: Date(), volumeKey: DriveTestHistory.key(for: volume), volumeName: volume.name,
                                  writeMBps: out.writeMBps, readMBps: out.readMBps,
                                  smallWritePerSecond: out.smallWritePerSecond, smallReadPerSecond: out.smallReadPerSecond,
                                  smart: health?.smart.rawValue ?? SMARTState.unknown.rawValue, testBytes: out.testBytes)
        if let previous = history.first {
            dropNote = DriveTestHistory.dropNote(current: rec, previous: previous)
        }
        history.insert(rec, at: 0)
        Self.saveQueue.async { _ = DriveTestHistory.add(rec) }
    }
}

// MARK: - Sheet

struct DriveCheckSheet: View {
    let volume: Volume
    @StateObject private var model: DriveCheckModel
    @Environment(\.dismiss) private var dismiss

    init(volume: Volume) {
        self.volume = volume
        _model = StateObject(wrappedValue: DriveCheckModel(volume: volume))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    speedCard
                    if model.state == .done, let o = model.outcome, o.error == nil,
                       o.readMBps != nil || o.writeMBps != nil {
                        codecCard(o)
                    }
                    healthCard
                }
                .padding(.bottom, 4)
            }
            footer
        }
        .padding(22)
        .frame(width: 640, height: 720)
        .background(Theme.windowBackground)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled(model.isBusy)
        .onDisappear { model.stop() }
    }

    // MARK: header / footer

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: volume.symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.brand))
            VStack(alignment: .leading, spacing: 2) {
                Text(volume.name).font(.system(size: 20, weight: .bold, design: .rounded)).lineLimit(1)
                Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
        }
    }

    private var subtitle: String {
        var parts = ["Speed and health", volume.kindLabel]
        if let h = model.health, !h.fsName.isEmpty { parts.append(h.fsName) }
        return parts.joined(separator: "  ·  ")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            if let line = lastTestedLine {
                Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                Text(line).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.isBusy {
                Button("Stop") { model.stop() }
                    .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                    .disabled(model.state == .stopping)
            }
            Button("Done") {
                model.stop()
                dismiss()
            }
            .buttonStyle(QuietButtonStyle())
            .keyboardShortcut(.cancelAction)
        }
    }

    /// Before a test: the last one. After a test: the one before it.
    private var lastTestedLine: String? {
        let list = model.history
        if model.state == .done, model.outcome?.error == nil {
            return list.count > 1 ? DriveTestHistory.lastLine(list[1]).replacingOccurrences(of: "Last tested", with: "Tested before on") : nil
        }
        return list.first.map(DriveTestHistory.lastLine)
    }

    // MARK: speed

    private var speedCard: some View {
        Card(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Speed").font(.system(size: 15, weight: .bold))
                    Spacer(minLength: 8)
                    if !model.isBusy, model.blockedReason == nil {
                        sizePicker
                    }
                }
                switch model.state {
                case .ready:
                    readyBody
                case .running, .stopping:
                    runningBody
                case .done:
                    doneBody
                case .stopped:
                    Text("Test stopped. Its files were removed.")
                        .font(.system(size: 13)).foregroundStyle(Theme.textSecondary)
                    startRow
                }
            }
        }
    }

    private var sizePicker: some View {
        Picker("", selection: $model.sizeGB) {
            Text("1 GB").tag(1)
            Text("4 GB").tag(4)
            Text("10 GB").tag(10)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 190)
        .help("How big a test file to write. Bigger gets past drive caches and gives a truer number.")
    }

    @ViewBuilder
    private var readyBody: some View {
        if let why = model.blockedReason {
            note(why, symbol: "exclamationmark.triangle.fill", color: Theme.amber)
        } else {
            Text(plan).font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            startRow
        }
    }

    private var plan: String {
        var s: String
        if let b = model.plannedBytes {
            s = "Writes a \(Fmt.bytes(b)) test file and reads it back"
            if Int64(model.sizeGB) * 1_000_000_000 > b { s += " (smaller than picked, to keep free space)" }
            s += model.smallFits ? ", then \(Fmt.count(DriveSpeedTest.smallDefaultCount)) small files." : "."
        } else {
            s = "Not enough room for a big test file, so only \(Fmt.count(DriveSpeedTest.smallDefaultCount)) small files are timed."
        }
        s += " Everything is deleted afterwards and nothing else on the drive is touched."
        if model.volume.kind == .boot { s += " On the startup disk the test runs in your temporary folder." }
        return s
    }

    private var startRow: some View {
        HStack {
            Spacer()
            Button {
                model.start()
            } label: {
                Label(model.state == .ready ? "Start Test" : "Test Again", systemImage: "speedometer")
            }
            .buttonStyle(GlowButtonStyle())
            .disabled(!model.canStart)
            .opacity(model.canStart ? 1 : 0.45)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var runningBody: some View {
        let p = model.progress
        let small = p.stage == .smallWriting || p.stage == .smallReading
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(small ? DriveVerdict.count(model.speed) : DriveVerdict.mb(model.speed))
                    .font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                Text(small ? "files a second" : "MB/s").font(.system(size: 14, weight: .semibold, design: .rounded))
                    .foregroundStyle(Theme.textSecondary)
                Spacer(minLength: 8)
                Text(Fmt.pct(p.fraction)).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(Theme.cyan)
            }
            SpeedGraph(values: model.graph).frame(height: 96)
            MeterBar(fraction: p.fraction, color: Theme.cyan, height: 6)
            Text(stageText(p)).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).monospacedDigit()
        }
    }

    private func stageText(_ p: DriveTestProgress) -> String {
        if model.state == .stopping { return "Stopping and removing the test files…" }
        switch p.stage {
        case .preparing: return "Getting ready…"
        case .writing: return "Writing a \(Fmt.bytes(p.bytesTotal)) test file. \(Fmt.bytes(p.bytesDone)) so far."
        case .reading: return "Reading it back. \(Fmt.bytes(p.bytesDone)) of \(Fmt.bytes(p.bytesTotal))."
        case .smallWriting: return "Writing small files. \(Fmt.count(p.filesDone)) of \(Fmt.count(p.filesTotal))."
        case .smallReading: return "Reading the small files. \(Fmt.count(p.filesDone)) of \(Fmt.count(p.filesTotal))."
        case .cleaning, .finished: return "Removing the test files…"
        }
    }

    @ViewBuilder
    private var doneBody: some View {
        if let o = model.outcome {
            if let err = o.error {
                note(err, symbol: "exclamationmark.triangle.fill", color: Theme.amber)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text(DriveVerdict.sentence(o))
                        .font(.system(size: 15, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    if !model.graph.isEmpty {
                        SpeedGraph(values: model.graph).frame(height: 70)
                    }
                    HStack(spacing: 0) {
                        cell("Write", o.writeMBps.map { "\(DriveVerdict.mb($0)) MB/s" } ?? "Not run",
                             o.testBytes > 0 ? "\(Fmt.bytes(o.testBytes)) file" : "no room", first: true)
                        cell("Read", o.readMBps.map { "\(DriveVerdict.mb($0)) MB/s" } ?? "Not run", "same file")
                        cell("Small files", o.smallWritePerSecond.map { "\(DriveVerdict.count($0))/s" } ?? "Not run",
                             o.smallCount > 0 ? "written, 64 KB each" : "no room")
                        cell("Small files", o.smallReadPerSecond.map { "\(DriveVerdict.count($0))/s" } ?? "Not run", "read")
                    }
                    if let s = DriveVerdict.smallFilesSentence(o) {
                        Text(s).font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let pace = DriveVerdict.paceNote(o, expected: model.expected) {
                        note(pace, symbol: "exclamationmark.triangle.fill", color: Theme.amber)
                    }
                    if let drop = model.dropNote {
                        note(drop, symbol: "arrow.down.right.circle.fill", color: Theme.amber)
                    }
                }
            }
            startRow
        }
    }

    private func cell(_ label: String, _ value: String, _ sub: String, first: Bool = false) -> some View {
        HStack(spacing: 0) {
            if !first {
                Rectangle().fill(Color.white.opacity(0.08)).frame(width: 1, height: 40).padding(.trailing, 10)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textSecondary)
                Text(value).font(.system(size: 15, weight: .bold, design: .rounded)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text(sub).font(.system(size: 11)).foregroundStyle(Color.white.opacity(0.45)).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ text: String, symbol: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(color)
            Text(text).font(.system(size: 12.5)).foregroundStyle(color)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: codecs

    private func codecCard(_ o: DriveSpeedOutcome) -> some View {
        Card(padding: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("What it can handle").font(.system(size: 15, weight: .bold))
                    Spacer(minLength: 8)
                    Text("Playback uses the read speed, recording and offloads the write speed.")
                        .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                HStack(spacing: 10) {
                    Text("Format").frame(maxWidth: .infinity, alignment: .leading)
                    Text("Data rate").frame(width: 100, alignment: .trailing)
                    Text("Playback").frame(width: 70, alignment: .center)
                    Text("Recording").frame(width: 70, alignment: .center)
                }
                .font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.textSecondary)
                VStack(spacing: 0) {
                    ForEach(DriveVerdict.codecs) { c in
                        HStack(spacing: 10) {
                            Text(c.name).font(.system(size: 12.5)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(c.detail).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                                .frame(width: 100, alignment: .trailing)
                            mark(o.readMBps == nil ? nil : DriveVerdict.plays(c, read: o.readMBps))
                                .frame(width: 70)
                            mark(o.writeMBps == nil ? nil : DriveVerdict.records(c, write: o.writeMBps))
                                .frame(width: 70)
                        }
                        .padding(.vertical, 5)
                        Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mark(_ ok: Bool?) -> some View {
        if let ok {
            Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ok ? Theme.good : Theme.amber)
                .help(ok ? "Fast enough" : "Too slow")
        } else {
            Text("–").font(.system(size: 12)).foregroundStyle(Theme.textTertiary)
        }
    }

    // MARK: health

    private var healthCard: some View {
        Card(padding: 18) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Health").font(.system(size: 15, weight: .bold))
                if let h = model.health {
                    let s = h.sentence
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: s.tone == .good ? "checkmark.seal.fill"
                              : (s.tone == .bad ? "exclamationmark.octagon.fill" : "info.circle.fill"))
                            .font(.system(size: 14))
                            .foregroundStyle(s.tone == .good ? Theme.good : (s.tone == .bad ? Theme.bad : Theme.textSecondary))
                        Text(s.text).font(.system(size: 13.5, weight: s.tone == .bad ? .bold : .semibold))
                            .foregroundStyle(s.tone == .bad ? Theme.bad : Color.white)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    VStack(spacing: 0) {
                        let rows = facts(h)
                        ForEach(rows.indices, id: \.self) { i in
                            FactRow(label: rows[i].0, value: rows[i].1)
                            Rectangle().fill(Color.white.opacity(0.05)).frame(height: 1)
                        }
                    }
                    if let n = h.formatNote {
                        Text(n).font(.system(size: 12)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Asking the drive…").font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                    }
                }
            }
        }
    }

    private func facts(_ h: DriveHealth) -> [(String, String)] {
        var rows: [(String, String)] = []
        if h.isNetwork {
            if let s = h.server { rows.append(("Server", s)) }
            if let p = h.networkProtocol { rows.append(("Protocol", p)) }
        } else {
            if let m = h.mediaName { rows.append(("Drive", m)) }
            var link = h.busProtocol ?? ""
            if let e = model.expected { link = link.isEmpty ? e.label.capitalizedFirstLetter : "\(link), \(e.label)" }
            if !link.isEmpty { rows.append(("Connection", link)) }
            if let s = h.solidState { rows.append(("Type", s ? "Solid state" : "Spinning hard drive")) }
        }
        if !h.fsName.isEmpty { rows.append(("Format", h.fsName + (h.readOnly ? ", read-only" : ""))) }
        if h.totalBytes > 0 {
            rows.append(("Free space", "\(Fmt.bytes(h.freeBytes)) of \(Fmt.bytes(h.totalBytes))"))
        }
        if let e = h.encrypted { rows.append(("Encrypted", e ? "Yes" : "No")) }
        if let b = h.blockSize, b > 0 { rows.append(("Block size", Fmt.bytes(Int64(b)))) }
        if let d = h.physicalDisk ?? h.deviceIdentifier { rows.append(("Disk", d)) }
        return rows
    }
}

private extension String {
    var capitalizedFirstLetter: String { isEmpty ? self : prefix(1).uppercased() + dropFirst() }
}
