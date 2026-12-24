import AppKit
import os

enum AxUiElementWindowType: String {
    case window
    case dialog
    /// Not even a real window
    case popup

    static func new(isWindow: Bool, isDialog: () -> Bool) -> AxUiElementWindowType {
        switch true {
            case !isWindow: .popup
            case isDialog(): .dialog
            default: .window
        }
    }
}

private let fileDialogIdentifiers: Set<String> = ["open-panel", "save-panel"]
private let fileDialogWindowIds = OSAllocatedUnfairLock<Set<UInt32>>(initialState: [])

func isFileDialog(_ windowId: UInt32) -> Bool {
    fileDialogWindowIds.withLock { $0.contains(windowId) }
}

func forgetFileDialog(_ windowId: UInt32) {
    _ = fileDialogWindowIds.withLock { $0.remove(windowId) }
}

private let titleBarButtonWindowIds = OSAllocatedUnfairLock<Set<UInt32>>(initialState: [])

func hasTitleBarButtons(_ windowId: UInt32) -> Bool {
    titleBarButtonWindowIds.withLock { $0.contains(windowId) }
}

func recordTitleBarButtons(_ windowId: UInt32, _ hasButtons: Bool) {
    titleBarButtonWindowIds.withLock {
        if hasButtons { $0.insert(windowId) } else { $0.remove(windowId) }
    }
}

extension AxAttributeSnapshot {
    func recordTitleBarButtons(_ windowId: UInt32) {
        guard let hasButtons = try? getUnlessTimeout(Ax.closeButtonAttr) != nil ||
            getUnlessTimeout(Ax.zoomButtonAttr) != nil ||
            getUnlessTimeout(Ax.fullscreenButtonAttr) != nil
        else { return }
        AppBundle.recordTitleBarButtons(windowId, hasButtons)
    }
}

// Covered by tests in ./axDumps in the repo root
extension AxUiElementMock {
    // 'isDialogHeuristic' function name is referenced in the guide
    func isDialogHeuristic(
        _ id: KnownBundleId?,
        _ windowLevel: MacOsWindowLevel?,
    ) -> Bool {
        (try? isDialogUnlessTimeout(id, windowLevel)) == true
    }

    private func isDialogUnlessTimeout(
        _ id: KnownBundleId?,
        _ windowLevel: MacOsWindowLevel?,
    ) throws -> Bool {
        // Note: a lot of windows don't have title on startup. So please don't rely on the title

        if id == ._1password, let windowLevel, windowLevel != .normalWindow {
            return true
        }

        if id == .iphonesimulator {
            return true
        }

        // Don't tile:
        // - Chrome cmd+f window ("AXUnknown" value)
        // - login screen (Yes fuck, it's also a window from Apple's API perspective) ("AXUnknown" value)
        // - XCode "Build succeeded" popup
        // - IntelliJ tooltips, context menus, drop downs
        // - macOS native file picker (IntelliJ -> "Open...") (kAXDialogSubrole value)
        //
        // Minimized windows or windows of a hidden app have subrole "AXDialog"
        if try getUnlessTimeout(Ax.subroleAttr) != kAXStandardWindowSubrole &&
            id != .qutebrowser // qutebrowser regular window has AXDialog subrole when decorations are disabled
        {
            return true
        }
        // Firefox: Picture in Picture window doesn't have minimize button.
        // todo. bug: when firefox shows non-native fullscreen, minimize button is disabled for all other non-fullscreen windows
        if try id?.isFirefox == true && isButtonEnabled(Ax.minimizeButtonAttr) != true {
            return true
        }
        if id == .photoBooth { return true }
        if id == .ghostty {
            return try isButtonEnabled(Ax.fullscreenButtonAttr) != true &&
                isButtonEnabled(Ax.closeButtonAttr) == true
        }
        // Heuristic: float windows without fullscreen button (such windows are not designed to be big)
        // - IntelliJ various dialogs (Rebase..., Edit commit message, Settings, Project structure)
        // - Finder copy file dialog
        // - System Settings
        // - Apple logo -> About this Mac
        // - Calculator
        // - Battle.net login dialog
        // Fullscreen button is presented but disabled:
        // - Safari -> Pinterest -> Log in with Google
        // - Kap screen recorder https://github.com/wulkano/Kap
        // - flameshot? https://github.com/nikitabobko/WinMux/issues/112
        // - Drata Agent https://github.com/nikitabobko/WinMux/issues/134
        if try isButtonEnabled(Ax.fullscreenButtonAttr) != true &&
            id != .gimp && // Gimp doesn't show fullscreen button

            // "Drag out" a tab out of Chrome window. Technically, it shouldn't be necessary, but
            // apparently there is some sort of race condition between users releasing mouse up and
            // Chrome reactivating the fullscreen button
            // todo: consider checking for fullscreen cirteria periodically (downside: will affect performance)
            id != .chrome &&

            id != .activityMonitor && // Activity Monitor doesn't show fullscreen button

            // Terminal apps and Emacs have an option to hide their title bars
            id != .alacritty && // ~/.alacritty.toml: window.decorations = "Buttonless"
            id != .kitty && // ~/.config/kitty/kitty.conf: hide_window_decorations titlebar-and-corners
            id != .wezterm &&
            id != .qutebrowser && // :set window.hide_decoration
            id != .iterm2 &&
            id != .emacs &&
            id?.isVscode != true && // "window.nativeFullScreen": false
            id != .steam
        {
            return true
        }
        return false
    }

    private func isButtonEnabled<Attr: ReadableAttr>(_ attr: Attr) throws -> Bool? where Attr.T == any AxUiElementMock {
        try getUnlessTimeout(attr)?.getUnlessTimeout(Ax.enabledAttr)
    }

    /// Alternative name: !isPopup
    ///
    /// Why do we need to filter out non-windows?
    /// - "floating by default" workflow
    /// - It's annoying that the focus command treats these popups as floating windows
    func isWindowHeuristic(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) -> Bool {
        (try? isWindowUnlessTimeout(axApp: axApp, id, activationPolicy, windowLevel)) == true
    }

    private func isWindowUnlessTimeout(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) throws -> Bool {
        if let windowLevel, windowLevel != .normalWindow,
            // Slowly roll out windowLevel for applications for which we have the appropriate dumps
            id == .slack || id == .chrome || id?.isFirefox == true || id == .braveBrowser || id == .screenstudio || id == .cleanshotx || id == .iterm2 || id == .finder
        {
            return false
        }

        let role = try getUnlessTimeout(Ax.roleAttr)
        if role == kAXSheetRole || role == kAXDrawerRole {
            return false
        }

        // Just don't do anything with "Ghostty Quick Terminal" windows.
        // Its position and size are managed by the Ghostty itself
        // https://github.com/nikitabobko/WinMux/issues/103
        // https://github.com/ghostty-org/ghostty/discussions/3512
        if try id == .ghostty && getUnlessTimeout(Ax.identifierAttr) == "com.mitchellh.ghostty.quickTerminal" {
            return false
        }

        if try id == .xcode && getUnlessTimeout(Ax.identifierAttr) == "open_quickly" {
            return false
        }

        if try id == .iterm2 && getUnlessTimeout(Ax.fullscreenButtonAttr) == nil {
            return false
        }

        if try activationPolicy == .accessory && getUnlessTimeout(Ax.closeButtonAttr) == nil && id != .steam {
            return false
        }

        if id?.isFirefox != true {
            return try isWindowHeuristicOld(axApp: axApp)
        }

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch (AXSubrole == AXDialog)
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        // - Share window purple "pill" indicator https://github.com/nikitabobko/WinMux/issues/1101. Title is not empty
        // - Tooltips on links mouse hover in browsers (Chrome, Firefox)
        // - Tooltips on buttons (e.g. new tab, Extensions) mouse hover in browsers (Chrome, Firefox). Title is not empty
        // Make sure that the following AXWindow remain windows:
        // - macOS native file picker ("Open..." menu) (subrole == kAXDialogSubrole)
        // - telegram image viewer (subrole == kAXFloatingWindowSubrole)
        // - Firefox non-native video fullscreen (about:config -> full-screen-api.macos-native-full-screen -> false, subrole == AXUnknown)
        return try getUnlessTimeout(Ax.closeButtonAttr) != nil ||
            getUnlessTimeout(Ax.fullscreenButtonAttr) != nil ||
            getUnlessTimeout(Ax.zoomButtonAttr) != nil ||
            getUnlessTimeout(Ax.minimizeButtonAttr) != nil ||

            getUnlessTimeout(Ax.isFocused) == true ||
            getUnlessTimeout(Ax.isMainAttr) == true ||
            axApp.getUnlessTimeout(Ax.focusedWindowAttr)?.windowId == self.containingWindowId() ||

            getUnlessTimeout(Ax.subroleAttr) == kAXStandardWindowSubrole
    }

    private func isWindowHeuristicOld(axApp: AxUiElementMock) throws -> Bool {
        let subrole = try getUnlessTimeout(Ax.subroleAttr)

        // Try to filter out incredibly weird popup like AXWindows without any buttons.
        // E.g.
        // - Sonoma (macOS 14) keyboard layout switch
        // - IntelliJ context menu (right mouse click)
        // - Telegram context menu (right mouse click)
        if try getUnlessTimeout(Ax.closeButtonAttr) == nil &&
            getUnlessTimeout(Ax.fullscreenButtonAttr) == nil &&
            getUnlessTimeout(Ax.zoomButtonAttr) == nil &&
            getUnlessTimeout(Ax.minimizeButtonAttr) == nil &&

            getUnlessTimeout(Ax.isFocused) == false &&
            getUnlessTimeout(Ax.isMainAttr) == false &&
            axApp.getUnlessTimeout(Ax.focusedWindowAttr)?.windowId != containingWindowId() &&

            subrole != kAXStandardWindowSubrole &&
            // Share window purple "pill" indicator has "Window" title https://github.com/nikitabobko/WinMux/issues/1101
            ["", "Window"].contains(getUnlessTimeout(Ax.titleAttr) ?? "")
        {
            return false
        }
        return subrole == kAXStandardWindowSubrole ||
            subrole == kAXDialogSubrole || // macOS native file picker ("Open..." menu) (kAXDialogSubrole value)
            subrole == kAXFloatingWindowSubrole
    }

    func getWindowType(
        axApp: AxUiElementMock,
        _ id: KnownBundleId?,
        _ activationPolicy: NSApplication.ActivationPolicy,
        _ windowLevel: MacOsWindowLevel?,
    ) -> AxUiElementWindowType {
        do {
            guard try isWindowUnlessTimeout(axApp: axApp, id, activationPolicy, windowLevel) else { return .popup }
            guard try isDialogUnlessTimeout(id, windowLevel) else { return .window }
            try rememberIfFileDialog()
            return .dialog
        } catch {
            return .popup
        }
    }

    private func rememberIfFileDialog() throws {
        guard let identifier = try getUnlessTimeout(Ax.identifierAttr), fileDialogIdentifiers.contains(identifier),
              let windowId = containingWindowId()
        else { return }
        _ = fileDialogWindowIds.withLock { $0.insert(windowId) }
    }
}
