import Common
import Foundation

@MainActor private var lastKnownNativeFocusedWindowId: UInt32? = nil
@MainActor private var requestedNativeFocusWindowId: UInt32? = nil

@MainActor
func resetFocusCacheForTests() {
    lastKnownNativeFocusedWindowId = nil
    requestedNativeFocusWindowId = nil
    resetNewWindowReturnTargetForTests()
}

@MainActor
func requestNativeFocus(_ window: Window?) {
    requestedNativeFocusWindowId = window?.windowId
}

@MainActor
func ownsNativeFocus(_ window: Window) -> Bool {
    window.windowId == requestedNativeFocusWindowId || window.windowId == lastKnownNativeFocusedWindowId
}

@MainActor
var isUnminimizeRequested: Bool {
    requestedNativeFocusWindowId.flatMap { Window.get(byId: $0) }?.parent is MacosMinimizedWindowsContainer
}

@MainActor
func focusWindowThatBecameFocusable(nativeFocused: Window?, couldFocusNativeFocused: Bool) {
    if let requested = requestedNativeFocusWindowId.flatMap({ Window.get(byId: $0) }), requested.participatesInWorkspaceFocus {
        requestNativeFocus(nil)
        _ = requested.focusWindow()
    } else if !couldFocusNativeFocused, let nativeFocused, nativeFocused.participatesInWorkspaceFocus, nativeFocused.focusWindow() {
        lastKnownNativeFocusedWindowId = nativeFocused.windowId
    }
}

/// The data should flow (from nativeFocused to focused) and
///                      (from nativeFocused to lastKnownNativeFocusedWindowId)
/// Alternative names: takeFocusFromMacOs, syncFocusFromMacOs
@MainActor func updateFocusCache(_ nativeFocused: Window?) {
    if nativeFocused?.parent is MacosPopupWindowsContainer {
        return
    }
    let lastKnownNativeFocusedWindowIdBefore = lastKnownNativeFocusedWindowId
    if nativeFocused?.windowId != lastKnownNativeFocusedWindowId {
        let focusBefore = focus
        if nativeFocused?.focusWindow() == true, let nativeFocused {
            recordNativeActivationFocusJump(from: focusBefore, to: nativeFocused)
        }
        lastKnownNativeFocusedWindowId = nativeFocused?.windowId
    }
    if let nativeFocused, nativeFocused.windowId == requestedNativeFocusWindowId, nativeFocused.nodeWorkspace != nil {
        requestNativeFocus(nil)
    }
    (nativeFocused?.app as? MacApp)?.lastNativeFocusedWindowId = nativeFocused?.windowId
    debugFocusLog(
        "updateFocusCache event=\(refreshSessionEvent.prettyDescription) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") lastKnownNative=\(lastKnownNativeFocusedWindowIdBefore?.description ?? "nil") -> \(lastKnownNativeFocusedWindowId?.description ?? "nil") logicalFocus=\(debugDescribe(focus))"
    )
}
