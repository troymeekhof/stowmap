import SwiftUI
import AppKit
import UniformTypeIdentifiers

// The look picker (Rec.709 / As shot / My LUT…), shared by the report contact sheets and dailies.

/// The contact-sheet look both reports use, saved in UserDefaults.
@MainActor
final class LookPrefs: ObservableObject {
    static let shared = LookPrefs()
    @Published var contactSheet: LookSetting = LookSetting.load(LookSetting.contactSheetKey) {
        didSet { contactSheet.save(LookSetting.contactSheetKey) }
    }
}

/// A compact menu: Rec.709 look, As shot, the last LUT, and "Choose a LUT…".
struct LookMenu: View {
    @Binding var setting: LookSetting

    var body: some View {
        Menu {
            Button { setting.choice = .rec709 } label: { item("Rec.709 look", setting.choice == .rec709) }
            Button { setting.choice = .asShot } label: { item("As shot", setting.choice == .asShot) }
            Divider()
            if let name = setting.lutName {
                Button { setting.choice = .lut } label: { item(name, setting.choice == .lut) }
            }
            Button("Choose a LUT (.cube)…") { pickLUT() }
        } label: {
            Text(setting.title).font(.system(size: 12))
        }
        .fixedSize()
        .help("How log footage is shown: a Rec.709 look built from the camera's published log curve and gamut, "
              + "as shot (flat), or through your own .cube LUT. HDR (HLG, PQ) is tone mapped to SDR.")
    }

    @ViewBuilder private func item(_ title: String, _ on: Bool) -> some View {
        if on { Label(title, systemImage: "checkmark") } else { Text(title) }
    }

    private func pickLUT() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if let cube = UTType(filenameExtension: "cube") { panel.allowedContentTypes = [cube] }
        panel.prompt = "Use LUT"
        panel.message = "Choose a .cube LUT made for your camera's log footage (1D or 3D, up to 65 points)."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let path = url.standardizedFileURL.path
        do {
            _ = try CubeFile.load(path)
            setting = LookSetting(choice: .lut, lutPath: path)
        } catch {
            let alert = NSAlert()
            alert.messageText = "\(url.lastPathComponent) couldn't be used"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }
}

/// "Contact sheet look: [Rec.709 ▾]" for the report options (copy form and Integrity setup).
struct ContactSheetLookRow: View {
    @ObservedObject private var prefs = LookPrefs.shared

    var body: some View {
        HStack(spacing: 8) {
            Text("Contact sheet look").font(.system(size: 12))
            LookMenu(setting: $prefs.contactSheet)
            Text("Log clips only. Proxies are never changed.")
                .font(.system(size: 11)).foregroundStyle(Theme.textSecondary).lineLimit(1)
            Spacer(minLength: 0)
        }
    }
}
