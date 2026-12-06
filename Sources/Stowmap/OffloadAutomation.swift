import Foundation
import AppKit
import UserNotifications

// When a card that fits a preset is plugged in: start the offload (Start automatically) or offer it
// with a one-click banner on the Copy screen. Once every file is verified on every destination,
// the card is ejected.

/// A card waiting for a yes: "Sony card A007 plugged in. Offload with ‘Shoot day’?"
struct OffloadPrompt: Identifiable {
    let id = UUID()
    var volumePath: String
    var volumeName: String
    var card: CardType?
    var presetIDs: [UUID]              // every preset that fits; the first is offered
    var problem: String?               // why it couldn't start, e.g. a destination drive is missing

    var presetID: UUID? { presetIDs.first }
    /// "Sony card A007"
    var cardText: String { card.map { "\($0.noun) \(volumeName)" } ?? volumeName }
}

@MainActor
final class OffloadAutomation: ObservableObject {
    static let shared = OffloadAutomation()

    @Published private(set) var prompts: [OffloadPrompt] = []

    private struct Tracked {
        let presetID: UUID
        let volumePath: String
        let label: String              // "A007"
        let destCount: Int
        let verify: VerifyMode
        let eject: Bool
    }

    private weak var transfer: TransferModel?
    private var active: [UUID: Tracked] = [:]      // queue job id → the card it is offloading
    private var dismissed = Set<String>()          // cards you said "Not now" to, until they're unplugged

    private init() {}

    /// Connects to the queue. Cards already plugged in get a banner, never an automatic start.
    func attach(_ t: TransferModel) {
        guard transfer !== t else { return }
        transfer = t
        t.onJobFinished = { [weak self] job in self?.jobFinished(job) }
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        for u in urls { inspect(u, allowAuto: false) }
        CardLedger.shared.attach(t)
    }

    func volumeMounted(_ url: URL) {
        inspect(url, allowAuto: true)
        CardLedger.shared.volumeMounted(url)         // card memory: safe to format, or what's new
    }

    func volumeUnmounted(_ url: URL) {
        let path = url.standardizedFileURL.path
        prompts.removeAll { $0.volumePath == path }
        dismissed.remove(path)
        CardLedger.shared.volumeUnmounted(url)
    }

    /// A preset is offloading this card, or offering to. Card memory stays quiet then.
    func hasActivity(volume path: String) -> Bool {
        isBusy(volume: path) || prompts.contains { $0.volumePath == path }
    }

    /// Looks at a drive off the main thread (reading a slow card's folders can take a moment).
    private func inspect(_ url: URL, allowAuto: Bool) {
        Task.detached(priority: .userInitiated) { [weak self] in
            guard CardDetect.isCardVolume(url) else { return }
            let path = url.standardizedFileURL.path
            let card = CardDetect.detect(root: path)
            let name = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? url.lastPathComponent
            await self?.handle(path: path, name: name, card: card, allowAuto: allowAuto)
        }
    }

    private func handle(path: String, name: String, card: CardType?, allowAuto: Bool) {
        guard transfer != nil, !isBusy(volume: path) else { return }
        let matches = PresetStore.shared.matching(volumeName: name, card: card).filter { p in
            // A preset's own destination drive is never treated as its card.
            !p.destinations.contains { $0 == path || $0.hasPrefix(path + "/") }
        }
        guard let first = matches.first else { return }
        let auto = matches.first { $0.autoStart }
        var ids = matches.map(\.id)
        if let auto {
            ids.removeAll { $0 == auto.id }
            ids.insert(auto.id, at: 0)
        }
        if allowAuto, let auto {
            if let problem = start(auto, path: path, name: name, card: card) {
                show(OffloadPrompt(volumePath: path, volumeName: name, card: card, presetIDs: ids, problem: problem))
            }
            return
        }
        guard !dismissed.contains(path) else { return }
        show(OffloadPrompt(volumePath: path, volumeName: name, card: card, presetIDs: ids, problem: nil))
        if !NSApp.isActive {
            let cardText = card.map { "\($0.noun) \(name)" } ?? name
            OffloadNotifier.post("\(cardText) plugged in. Offload it with ‘\(first.name)’?", offerVolume: path)
        }
    }

    private func show(_ prompt: OffloadPrompt) {
        prompts.removeAll { $0.volumePath == prompt.volumePath }
        prompts.append(prompt)
    }

    /// A job for this card is waiting or running. Forgets jobs that were taken out of the queue.
    private func isBusy(volume path: String) -> Bool {
        guard let transfer else { return false }
        for (id, t) in active {
            let job = transfer.queue.first { $0.id == id }
            if job == nil || job?.isFinished == true { active[id] = nil; continue }
            if t.volumePath == path { return true }
        }
        return false
    }

    // MARK: banner actions

    /// [Offload] on the banner, or picking another preset from it.
    func accept(_ prompt: OffloadPrompt, presetID: UUID? = nil) {
        guard let id = presetID ?? prompt.presetID, let preset = PresetStore.shared.preset(id) else {
            prompts.removeAll { $0.id == prompt.id }
            return
        }
        guard FileManager.default.fileExists(atPath: prompt.volumePath) else {
            prompts.removeAll { $0.id == prompt.id }
            return
        }
        if isBusy(volume: prompt.volumePath) {
            prompts.removeAll { $0.id == prompt.id }
            return
        }
        if let problem = start(preset, path: prompt.volumePath, name: prompt.volumeName, card: prompt.card),
           let i = prompts.firstIndex(where: { $0.id == prompt.id }) {
            prompts[i].problem = problem
            if presetID != nil {
                prompts[i].presetIDs.removeAll { $0 == id }
                prompts[i].presetIDs.insert(id, at: 0)
            }
        }
    }

    /// [Not now]: hides the banner until the card is plugged in again.
    func dismiss(_ prompt: OffloadPrompt) {
        prompts.removeAll { $0.id == prompt.id }
        dismissed.insert(prompt.volumePath)
    }

    /// Lines up the offload. Returns why it couldn't, or nil once it's in the queue.
    @discardableResult
    func start(_ preset: OffloadPreset, path: String, name: String, card: CardType?) -> String? {
        guard let transfer else { return "The copy queue isn't ready yet." }
        let dests = Array(preset.destinations.prefix(OffloadPreset.maxDestinations))
        guard !dests.isEmpty else { return "‘\(preset.name)’ has no destination yet. Add one in Manage Presets." }
        let missing = dests.filter { !Self.isFolder($0) }.map(Self.driveName)
        if !missing.isEmpty {
            return "\(Self.list(missing)) \(missing.count == 1 ? "isn't" : "aren't") plugged in, so ‘\(preset.name)’ can't start."
        }
        let used = Self.usedBytes(path)
        for d in dests {
            let free = Self.freeBytes(d)
            if used > 0, free > 0, free < used {
                return "\(Self.driveName(d)) has \(Fmt.bytes(free)) free; this card holds \(Fmt.bytes(used))."
            }
        }

        let label = preset.usesReel ? preset.reel() : name
        let sub = preset.folder(card: name)
        var targets: [String] = []
        for d in dests {
            let target = sub.isEmpty ? d : (d as NSString).appendingPathComponent(sub)
            do {
                try FileManager.default.createDirectory(atPath: target, withIntermediateDirectories: true)
            } catch {
                return "Couldn't make the folder on \(Self.driveName(d)): \(error.localizedDescription)"
            }
            targets.append(target)
        }

        // With a subfolder, the card's contents go inside it; without one, the card lands as its own folder.
        let sources: [String]
        if sub.isEmpty {
            sources = [path]
        } else {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
            sources = names.filter { !TransferPlanner.skips($0, preset.options) }.sorted()
                .map { (path as NSString).appendingPathComponent($0) }
        }
        guard !sources.isEmpty else { return "\(name) is empty. Nothing to offload." }

        let n = targets.count
        let place = Self.list(dests.map(Self.driveName)) + (sub.isEmpty ? "" : " › " + sub)
        let detail = "\(preset.name)  ·  \(used > 0 ? Fmt.bytes(used) + " to " : "to ")\(place)  ·  \(preset.options.hash.title)"
        let id = transfer.enqueueCopy(sources: sources, dests: targets, options: preset.options,
                                      title: "Offload \(label)", detail: detail,
                                      bytes: used * (preset.options.verify == .off ? 1 : 2))
        active[id] = Tracked(presetID: preset.id, volumePath: path, label: label, destCount: n,
                             verify: preset.options.verify, eject: preset.ejectWhenVerified)
        PresetStore.shared.bumpReel(preset.id)
        prompts.removeAll { $0.volumePath == path }
        OffloadNotifier.post("Offloading \(label) to \(place).")
        return nil
    }

    // MARK: when the job ends

    private func jobFinished(_ job: QueueJob) {
        guard let t = active.removeValue(forKey: job.id) else { return }
        let drives = "\(t.destCount) drive\(t.destCount == 1 ? "" : "s")"
        switch job.state {
        case .done:
            if t.verify == .off {
                // Never eject a card whose copies weren't checked.
                OffloadNotifier.post("\(t.label) is copied to \(drives). Verify was off, so the card stays in.")
                return
            }
            let clean = job.result.map { s in
                s.phase == .finished && s.problems.isEmpty && s.destDead.allSatisfy { $0 == nil }
            } ?? false
            guard clean else {
                OffloadNotifier.post("\(t.label) needs attention. Not every file was verified, so the card stays in.")
                return
            }
            if t.eject && FileManager.default.fileExists(atPath: t.volumePath) {
                eject(t, drives: drives)
            } else {
                OffloadNotifier.post("\(t.label) is offloaded and verified on \(drives). Safe to format.")
            }
        case .attention:
            OffloadNotifier.post("\(t.label) needs attention. Some files didn't verify, so the card stays in.")
        case .stopped:
            OffloadNotifier.post("\(t.label) was stopped before it finished. The card stays in.")
        case .waiting, .running:
            break
        }
    }

    /// Unmounts and ejects the card. The system does the work off the main thread.
    private func eject(_ t: Tracked, drives: String) {
        let label = t.label
        FileManager.default.unmountVolume(at: URL(fileURLWithPath: t.volumePath),
                                          options: [.allPartitionsAndEjectDisk]) { error in
            let failed = error != nil
            Task { @MainActor in
                if failed {
                    OffloadNotifier.post("\(label) is offloaded and verified on \(drives), but it couldn't be ejected. Something may still be using it.")
                } else {
                    OffloadNotifier.post("\(label) is offloaded and verified on \(drives). Safe to format.")
                }
            }
        }
    }

    // MARK: drives

    nonisolated static func isFolder(_ path: String) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &d) && d.boolValue
    }

    /// "Footage SSD" for /Volumes/Footage SSD/Jobs; the folder name for anything else.
    nonisolated static func driveName(_ path: String) -> String {
        let parts = (path as NSString).pathComponents
        if parts.count >= 3, parts[1] == "Volumes" { return parts[2] }
        return (path as NSString).lastPathComponent
    }

    nonisolated static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "")
        }
    }

    nonisolated static func usedBytes(_ volume: String) -> Int64 {
        guard let rv = try? URL(fileURLWithPath: volume).resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey])
        else { return 0 }
        return max(0, Int64(rv.volumeTotalCapacity ?? 0) - Int64(rv.volumeAvailableCapacity ?? 0))
    }

    nonisolated static func freeBytes(_ path: String) -> Int64 {
        guard let rv = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeAvailableCapacityKey,
                                                                                .volumeAvailableCapacityForImportantUsageKey])
        else { return 0 }
        return max(Int64(rv.volumeAvailableCapacity ?? 0), rv.volumeAvailableCapacityForImportantUsage ?? 0)
    }
}

/// System notifications for offloads. Asks for permission the first time; if that's refused, stays quiet.
@MainActor
enum OffloadNotifier {
    private static let presenter = OffloadNotificationPresenter()
    private static var ready = false

    static let offerCategory = "stowmap.offer"
    static let offloadAction = "stowmap.offload"

    /// `offerVolume`: a card waiting for a yes. The notification gets an Offload button that starts it.
    static func post(_ body: String, offerVolume: String? = nil) {
        // Notifications need a real app bundle (not a bare binary from `swift run` or the self-test).
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundlePath.hasSuffix(".app") else { return }
        let center = UNUserNotificationCenter.current()
        if !ready {
            center.delegate = presenter
            let offload = UNNotificationAction(identifier: offloadAction, title: "Offload", options: [])
            center.setNotificationCategories([UNNotificationCategory(identifier: offerCategory, actions: [offload],
                                                                     intentIdentifiers: [], options: [])])
            ready = true
        }
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.body = body
            content.sound = .default
            if let offerVolume {
                content.categoryIdentifier = offerCategory
                content.userInfo = ["volume": offerVolume]
            }
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
        }
    }
}

/// Shows offload banners even while Stowmap is in front.
final class OffloadNotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Offload on the notification starts the card's offload; clicking the notification itself opens Copy & Verify.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let volume = response.notification.request.content.userInfo["volume"] as? String
        let action = response.actionIdentifier
        Task { @MainActor in
            if let volume {
                let auto = OffloadAutomation.shared
                if action == OffloadNotifier.offloadAction, let prompt = auto.prompts.first(where: { $0.volumePath == volume }) {
                    auto.accept(prompt)
                    if let p = auto.prompts.first(where: { $0.volumePath == volume }), let problem = p.problem {
                        OffloadNotifier.post(problem)
                    }
                } else {
                    NSApp.activate(ignoringOtherApps: true)
                    NotificationCenter.default.post(name: .stowmapShowCopy, object: nil)
                }
            }
        }
        completionHandler()
    }
}

extension Notification.Name {
    /// Opens the Copy & Verify screen (a card notification was clicked).
    static let stowmapShowCopy = Notification.Name("stowmapShowCopy")
}
