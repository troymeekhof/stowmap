import SwiftUI
import AppKit

// The Queue screen: every copy, check, integrity check, search and render on one full page.
// Overall progress and speed for the whole run at the top, running jobs as cards, then what's
// waiting (drag to reorder) and what's finished (Try Again, Show in Finder).

struct QueueBoardView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var transfer: TransferModel
    @State private var dropTarget: UUID?
    private let endID = UUID()

    private var running: [QueueJob] { transfer.queue.filter { $0.state == .running } }
    private var waiting: [QueueJob] { transfer.queue.filter { $0.state == .waiting } }
    private var finished: [QueueJob] { transfer.queue.filter(\.isFinished) }

    private var subtitle: String {
        if transfer.queue.isEmpty { return "Every copy, check, integrity check, duplicate search and render you start shows here." }
        var parts = ["\(running.count) running", "\(waiting.count) waiting", "\(finished.count) finished"]
        if transfer.isBusy { parts.append(transfer.queueETA ?? "working out the time left") }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ToolHeader(title: "Queue", subtitle: subtitle) {
                if transfer.isBusy && transfer.runningCount + transfer.waitingCount > 1 {
                    Button { transfer.stopQueue() } label: { Label("Stop All", systemImage: "stop.fill") }
                        .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                        .help("Stop every job that is running or waiting")
                }
                if !finished.isEmpty {
                    Button { transfer.clearFinished() } label: { Label("Clear Finished", systemImage: "checkmark.circle") }
                        .buttonStyle(QuietButtonStyle())
                }
                Button { withAnimation(.easeOut(duration: 0.18)) { transfer.inspectID = nil; model.pane = .copy } } label: {
                    Label("New Copy", systemImage: "plus")
                }
                .buttonStyle(QuietButtonStyle(tint: Theme.cyan))
            }
            if transfer.queue.isEmpty {
                Card(padding: 22) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Nothing in the queue").font(.system(size: 17, weight: .semibold, design: .rounded))
                        Text("Jobs on separate drives run at the same time, and so do jobs sharing an SSD fast enough for both. Jobs on the same hard drive, card or network take turns.")
                            .font(.system(size: 12.5)).foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        options.padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Spacer(minLength: 0)
            } else {
                overview
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !running.isEmpty {
                            section("Running", count: running.count)
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 330), spacing: 12)], spacing: 12) {
                                ForEach(running) { job in RunningCard(job: job, run: transfer.runs[job.id]).onTapGesture { open(job) } }
                            }
                        }
                        if !waiting.isEmpty {
                            section("Waiting", count: waiting.count, note: "Drag to change the order")
                            VStack(spacing: 4) {
                                ForEach(waiting) { job in waitingRow(job) }
                                if waiting.count > 1 { endDrop }
                            }
                            .animation(.easeOut(duration: 0.15), value: waiting.map(\.id))
                        }
                        if !finished.isEmpty {
                            section("Finished", count: finished.count)
                            VStack(spacing: 4) {
                                ForEach(finished.reversed()) { job in finishedRow(job) }
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 30).padding(.bottom, 18)
    }

    // MARK: overview

    private var overview: some View {
        let f = transfer.queueFraction
        return Card(padding: 18) {
            HStack(alignment: .center, spacing: 22) {
                ZStack {
                    Circle().stroke(Color.white.opacity(0.08), lineWidth: 12)
                    Circle().trim(from: 0, to: max(0.005, f))
                        .stroke(Theme.green, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.3), value: f)
                    VStack(spacing: 2) {
                        Text(Fmt.pct(f)).font(.system(size: 30, weight: .bold, design: .rounded)).monospacedDigit()
                        Text(transfer.isBusy ? "of the queue" : "done").font(.system(size: 11)).foregroundStyle(Theme.textSecondary)
                    }
                }
                .frame(width: 140, height: 140)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(String(format: "%.0f", transfer.totalSpeed / 1_000_000))
                            .font(.system(size: 34, weight: .bold, design: .rounded)).monospacedDigit()
                        Text("MB/s").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.textSecondary)
                        Spacer(minLength: 8)
                        Text("Whole queue, from its first second").font(.system(size: 11)).foregroundStyle(Theme.textTertiary)
                    }
                    SpeedGraph(values: transfer.queueGraph.isEmpty ? [0, 0] : transfer.queueGraph)
                        .frame(height: 80)
                    HStack(spacing: 28) {
                        Stat(label: "Time left", value: transfer.isBusy ? (transfer.queueETA ?? "working it out") : "—")
                        Stat(label: "Elapsed", value: transfer.queueStartedAt.map { Fmt.duration(Date().timeIntervalSince($0)) } ?? "—")
                        Stat(label: "Jobs", value: "\(finished.count) of \(transfer.queue.count) done")
                        Stat(label: "Running", value: "\(running.count) at once")
                        Spacer(minLength: 0)
                    }
                }
                options.frame(width: 210)
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(isOn: $transfer.rendersLast) { Text("Proxies, dailies & JPEGs last") }
                .help("Renders wait behind every copy and check, so each card is offloaded first.")
            Toggle(isOn: $transfer.autoRetry) { Text("Try failed copies again") }
                .help("A copy that doesn't finish cleanly is tried once more on its own: right away if its files are there, or when its card is plugged back in.")
            Toggle(isOn: $transfer.ejectWhenDone) { Text("Eject drives when done") }
                .help("Each drive is ejected once the last job in the queue that uses it is done. A drive stays in if a job on it needs attention or was stopped.")
        }
        .toggleStyle(.checkbox)
        .font(.system(size: 12))
        .foregroundStyle(Theme.textSecondary)
    }

    private func section(_ title: String, count: Int, note: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .bold, design: .rounded))
            Text("\(count)").font(.system(size: 12, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.textSecondary)
            Spacer()
            if let note { Text(note).font(.system(size: 11)).foregroundStyle(Theme.textTertiary) }
        }
        .padding(.horizontal, 4)
    }

    // MARK: rows

    private func waitingRow(_ job: QueueJob) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal").font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.textSecondary.opacity(0.7)).frame(width: 12)
            Image(systemName: kindSymbol(job.kind)).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.textSecondary).frame(width: 16)
            Text(job.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(waitingLine(job)).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            Button("Start Next") { transfer.moveWaitingToFront(job.id) }
                .buttonStyle(QuietButtonStyle())
                .disabled(!transfer.canMove(job.id, up: true))
            Button { transfer.remove(job.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.textSecondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Take out of the queue")
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.04)))
        .overlay(alignment: .top) {
            if dropTarget == job.id { Capsule().fill(Theme.cyan).frame(height: 2).offset(y: -3) }
        }
        .contentShape(Rectangle())
        .onTapGesture { open(job) }
        .draggable(job.id.uuidString) {
            Text(job.title).font(.system(size: 12, weight: .semibold))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.7)))
        }
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let id = UUID(uuidString: raw) else { return false }
            transfer.moveWaiting(id, before: job.id)
            return true
        } isTargeted: { on in
            if on { dropTarget = job.id } else if dropTarget == job.id { dropTarget = nil }
        }
    }

    private var endDrop: some View {
        Color.clear.frame(maxWidth: .infinity).frame(height: 26).contentShape(Rectangle())
            .overlay(alignment: .top) { if dropTarget == endID { Capsule().fill(Theme.cyan).frame(height: 2) } }
            .dropDestination(for: String.self) { items, _ in
                guard let raw = items.first, let id = UUID(uuidString: raw) else { return false }
                transfer.moveWaitingToEnd(id)
                return true
            } isTargeted: { on in
                if on { dropTarget = endID } else if dropTarget == endID { dropTarget = nil }
            }
    }

    private func finishedRow(_ job: QueueJob) -> some View {
        let tint: Color = job.state == .done ? Theme.good : (job.state == .attention ? Theme.warn : Theme.amber)
        let symbol = job.state == .done ? "checkmark.circle.fill" : (job.state == .attention ? "exclamationmark.triangle.fill" : "stop.circle")
        return HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(tint).frame(width: 16)
            Text(job.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
            Text(finishedLine(job)).font(.system(size: 11.5))
                .foregroundStyle(job.state == .attention ? Theme.warn : Theme.textSecondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            if transfer.canRetry(job.id) {
                Button { retry(job) } label: { Label("Try Again", systemImage: "arrow.clockwise") }
                    .buttonStyle(QuietButtonStyle(tint: Theme.amber))
                    .help("Copies what's missing and checks what's already there. Nothing is replaced.")
            }
            if job.kind == .copy, let d = job.dests.first {
                Button { Finder.open(d.path) } label: { Image(systemName: "folder") }
                    .buttonStyle(QuietButtonStyle())
                    .help("Show the destination in Finder")
            }
            Button { transfer.remove(job.id) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.textSecondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.plain)
            .help("Clear from the list")
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.white.opacity(0.03)))
        .contentShape(Rectangle())
        .onTapGesture { open(job) }
    }

    private func waitingLine(_ job: QueueJob) -> String {
        if let a = job.after, let copy = transfer.queue.first(where: { $0.id == a }), !copy.isFinished {
            return "after \(copy.title)  ·  " + job.detail
        }
        if let why = transfer.waitReason[job.id] { return "for \(why)  ·  " + job.detail }
        return job.detail
    }

    private func finishedLine(_ job: QueueJob) -> String {
        let place = job.detail.components(separatedBy: "  ·  ").first { $0.contains(" to ") }
        let tries = job.tries > 1 ? "try \(job.tries)" : nil
        return [job.summary, place, tries].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ·  ")
    }

    private func retry(_ job: QueueJob) {
        if !transfer.retry(job.id) {
            let a = NSAlert()
            a.messageText = "\(job.title) can't start again yet"
            a.informativeText = "Its files or one of its destinations aren't plugged in. Plug the drive back in and choose Try Again."
            a.runModal()
        }
    }

    private func open(_ job: QueueJob) {
        withAnimation(.easeOut(duration: 0.18)) {
            switch job.kind {
            case .integrity: model.pane = .integrity
            case .duplicates: model.pane = .duplicates
            case .copy, .check, .proxies, .photos, .dailies:
                transfer.inspectID = job.id
                model.pane = .copy
            }
        }
    }
}

func kindSymbol(_ kind: QueueJob.Kind) -> String {
    switch kind {
    case .copy: return "arrow.right.circle.fill"
    case .check: return "checklist"
    case .integrity: return "checkmark.shield.fill"
    case .duplicates: return "doc.on.doc.fill"
    case .proxies: return "film"
    case .photos: return "camera.aperture"
    case .dailies: return "play.rectangle.fill"
    }
}

/// One running job: what it is, where it's going, its bar, speed, time left and the file in hand.
private struct RunningCard: View {
    @EnvironmentObject var transfer: TransferModel
    let job: QueueJob
    let run: JobRun?

    var body: some View {
        if let run { Live(job: job, run: run) } else { Inner(job: job, run: nil) }
    }

    /// Redraws as the copy's own numbers change (graph, file in hand).
    private struct Live: View {
        let job: QueueJob
        @ObservedObject var run: JobRun
        var body: some View { Inner(job: job, run: run) }
    }

    private struct Inner: View {
        @EnvironmentObject var transfer: TransferModel
        let job: QueueJob
        let run: JobRun?

        var body: some View {
            Card(padding: 14) {
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 8) {
                        Image(systemName: kindSymbol(job.kind)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.cyan)
                        Text(job.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 6)
                        if transfer.canPause(job.id) {
                            Button {
                                if transfer.isPaused(job.id) { transfer.resume(job.id) } else { transfer.pause(job.id) }
                            } label: { Image(systemName: transfer.isPaused(job.id) ? "play.fill" : "pause.fill") }
                                .buttonStyle(QuietButtonStyle())
                                .help(transfer.isPaused(job.id) ? "Resume" : "Pause")
                        }
                        Button { transfer.stop(job.id) } label: { Image(systemName: "stop.fill") }
                            .buttonStyle(QuietButtonStyle(tint: Theme.bad))
                            .help("Stop this job. The rest of the queue carries on.")
                    }
                    Text(job.detail).font(.system(size: 11.5)).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                    HStack(alignment: .firstTextBaseline) {
                        Text(Fmt.pct(job.fraction)).font(.system(size: 26, weight: .bold, design: .rounded)).monospacedDigit()
                        Spacer()
                        Text(speedText).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                        Text(etaText).font(.system(size: 12)).foregroundStyle(Theme.textSecondary).monospacedDigit()
                    }
                    MeterBar(fraction: job.fraction, color: Theme.cyan, height: 6)
                        .animation(.easeOut(duration: 0.3), value: job.fraction)
                    if let run, run.graph.count > 1 {
                        SpeedGraph(values: run.graph).frame(height: 42)
                    }
                    Text(nowLine).font(.system(size: 11)).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                }
            }
        }

        private var speed: Double { run?.liveSpeed ?? transfer.external[job.id]?.speed ?? 0 }
        private var speedText: String { speed > 0 ? String(format: "%.0f MB/s", speed / 1_000_000) : "" }
        private var etaText: String { run?.eta ?? transfer.external[job.id]?.eta ?? "" }
        private var nowLine: String {
            if let ext = transfer.external[job.id] { return ext.line }
            if let run, !run.snap.currentName.isEmpty { return "Now: \(run.snap.currentName)" }
            return job.tries > 1 ? "Try \(job.tries)" : " "
        }
    }
}
