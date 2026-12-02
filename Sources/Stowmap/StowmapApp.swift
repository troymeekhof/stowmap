import SwiftUI
import AppKit
import Sparkle

/// `Stowmap --selftest` runs the copy and checksum checks and exits; otherwise the app starts.
@main
enum Launcher {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run()) }
        StowmapApp.main()
    }
}

struct StowmapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @StateObject private var transfer = TransferModel()
    @StateObject private var integrity = IntegrityModel()

    init() {
        _ = Updater.shared   // start Sparkle at launch so daily background checks run
    }

    var body: some Scene {
        Window("Stowmap", id: "main") {
            ContentView()
                .environmentObject(model)
                .environmentObject(transfer)
                .environmentObject(integrity)
                .environmentObject(Updater.shared)
                .frame(minWidth: 1100, minHeight: 640)
                .background(Theme.windowBackground)
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
                .onAppear {
                    transfer.expectedFiles = { [weak model] path in model?.fileCount(atPath: path) }
                    integrity.findOnDrives = { [weak model] names in model?.filesNamed(names) ?? [:] }
                    integrity.scannedDrives = { [weak model] in model?.scannedRoots().map(\.name) ?? [] }
                    // One queue for copies, copy checks, integrity checks and duplicate searches.
                    integrity.queue = transfer
                    model.queue = transfer
                    transfer.runners[.integrity] = TransferModel.Runner(
                        start: { [weak integrity] job in integrity?.begin(job) },
                        stop: { [weak integrity] in integrity?.stop() },
                        pause: { [weak integrity] in integrity?.pause() },
                        resume: { [weak integrity] in integrity?.resume() })
                    transfer.runners[.duplicates] = TransferModel.Runner(
                        start: { [weak model] job in model?.runDuplicates(job) },
                        stop: { [weak model] in model?.cancelDuplicates() },
                        pause: nil, resume: nil)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1200, height: 780)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Updater.shared.checkForUpdates() }
            }
            CommandGroup(replacing: .newItem) {
                Button("Scan a Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Scan All Drives") { model.scanAll() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

// MARK: - Updates (Sparkle; feed + public key in Info.plist)

@MainActor
final class Updater: ObservableObject {
    static let shared = Updater()

    private let controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @Published private(set) var canCheck = false

    private init() {
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func checkForUpdates() {
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }
}
