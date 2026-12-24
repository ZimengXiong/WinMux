    import Common
    import Foundation
    import SwiftUI
    
private let winmuxRepositoryURL = "https://github.com/zimengxiong/winmux"
private let winmuxNewIssueURL = "https://github.com/zimengxiong/winmux/issues/new/choose"

    @MainActor
    public func menuBar(
        viewModel: TrayMenuModel,
        checkForUpdates: (() -> Void)? = nil,
    ) -> some Scene { // todo should it be converted to "SwiftUI struct"?
        MenuBarExtra(isInserted: Binding(
            get: { viewModel.isMenuBarIconVisible },
            set: { _ = viewModel.setIfChanged(\.isMenuBarIconVisible, $0) },
        )) {
            let shortIdentification = "\(winMuxAppName) v\(winMuxAppVersion) \(gitShortHash)"
            let identification      = "\(winMuxAppName) v\(winMuxAppVersion) \(gitHash)"
        Text(shortIdentification)
        Button("Copy to clipboard") { identification.copyToClipboard() }
            .keyboardShortcut("C", modifiers: .command)
        Divider()
        Button(viewModel.isEnabled ? "Disable" : "Enable") {
            Task {
                try await runLightSession(.menuBarButton, .forceRun) { () throws in
                    _ = try await EnableCommand(args: EnableCmdArgs(rawArgs: [], targetState: .toggle))
                        .run(.defaultEnv, .emptyStdin)
                }
            }
        }.keyboardShortcut("E", modifiers: .command)
        OpenShortcutSettingsButton()
        if let checkForUpdates {
            Button("Check for Updates…") {
                checkForUpdates()
            }
        }
        Button("GitHub Repository") {
            openURLString(winmuxRepositoryURL)
        }
        Button("File an issue...") {
            openURLString(winmuxNewIssueURL)
        }
        Button("Quit \(winMuxAppName)") {
            Task {
                defer { terminateApp() }
                try await terminationHandler.beforeTermination()
            }
        }.keyboardShortcut("Q", modifiers: .command)
    } label: {
        if viewModel.isEnabled {
            MenuBarAppIcon().environmentObject(viewModel)
        } else {
            Image(systemName: "pause.circle.fill")
                .resizable()
                .aspectRatio(contentMode: .fit)
        }
    }
}

@MainActor
public final class WinMuxAppDelegate: NSObject, NSApplicationDelegate {
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard TrayMenuModel.shared.setIfChanged(\.isMenuBarIconVisible, true) else { return true }
        ShortcutSettingsModel.shared.requestWindowOpen()
        return false
    }
}

@MainActor @ViewBuilder
func openConfigButton(showShortcutGroup: Bool = false) -> some View {
    let button = Button("Open config") {
        switch findCustomConfigUrl() {
            case .file(let url):
                NSWorkspace.shared.open(url)
            case .noCustomConfigExists:
                let createdUrl = try? ensureBootstrapConfigExistsIfNeeded()
                NSWorkspace.shared.open(createdUrl ?? preferredEditableConfigUrl())
            case .ambiguousConfigError:
                NSWorkspace.shared.open(preferredEditableConfigUrl())
        }
    }.keyboardShortcut(",", modifiers: .command)
    if showShortcutGroup {
        shortcutGroup(label: Text("⌘ ,"), content: button)
    } else {
        button
    }
}

@MainActor @ViewBuilder
func reloadConfigButton(showShortcutGroup: Bool = false) -> some View {
    if let token: RunSessionGuard = .isServerEnabled {
        let button = Button("Reload config") {
            Task {
                try await runLightSession(.menuBarButton, token) { _ = try await reloadConfig() }
            }
        }.keyboardShortcut("R", modifiers: .command)
        if showShortcutGroup {
            shortcutGroup(label: Text("⌘ R"), content: button)
        } else {
            button
        }
    }
}

@MainActor
private func openURLString(_ urlString: String) {
    guard let url = URL(string: urlString) else { return }
    NSWorkspace.shared.open(url)
}

func shortcutGroup(label: some View, content: some View) -> some View {
    GroupBox {
        VStack(alignment: .trailing, spacing: 6) {
            label
                .foregroundStyle(Color.secondary)
            content
        }
    }
}
