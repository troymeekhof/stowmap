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
                    OffloadAutomation.shared.attach(transfer)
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
            CommandGroup(replacing: .appInfo) {
                Button("About Stowmap") { About.show() }
            }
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

/// The About panel: version, maker and a link to the website.
@MainActor
enum About {
    static func show() {
        let credits = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]
        let quiet: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        credits.append(NSAttributedString(string: "Built by Troy Meekhof at Grand Rapids Marketing Company.\n", attributes: body))
        credits.append(NSAttributedString(string: "See what's taking up space, check files for damage, and copy with verification.\n\n", attributes: quiet))
        var link = body
        link[.link] = URL(string: "https://troymeekhof.github.io/stowmap/")
        credits.append(NSAttributedString(string: "troymeekhof.github.io/stowmap", attributes: link))
        credits.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: credits.length))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            NSApplication.AboutPanelOptionKey(rawValue: "Copyright"): "© 2026 Troy Meekhof, Grand Rapids Marketing Company",
        ])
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
