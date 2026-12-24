import AppKit

@MainActor
final class MonitorConfigurationObserver: NSObject {
    static let shared = MonitorConfigurationObserver()

    private var observer: NSObjectProtocol?
    private var powerObservers: [NSObjectProtocol] = []
    private var screenChangeGeneration: UInt64 = 0
    private var thawTask: Task<Void, Never>?
    private var isSleeping = false

    override private init() {
        super.init()
    }

    func prepareForStartup() {
        refreshMonitorPolicy(refreshReason: "MonitorConfigurationObserver.prepareForStartup")
    }

    func startObserving() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main,
        ) { _ in
            MainActor.assumeIsolated {
                MonitorConfigurationObserver.shared.handleScreenParametersChanged()
            }
        }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            observePower(name) { $0.handleSleep() }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            observePower(name) { $0.handleWake() }
        }
        let lockCenter = DistributedNotificationCenter.default()
        lockCenter.addObserver(
            self,
            selector: #selector(screenDidLock),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately,
        )
        lockCenter.addObserver(
            self,
            selector: #selector(screenDidUnlock),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            suspensionBehavior: .deliverImmediately,
        )
    }

    private func observePower(
        _ name: Notification.Name,
        _ handler: @escaping @MainActor @Sendable (MonitorConfigurationObserver) -> Void,
    ) {
        powerObservers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: name,
            object: nil,
            queue: .main,
        ) { _ in
            MainActor.assumeIsolated {
                handler(MonitorConfigurationObserver.shared)
            }
        })
    }

    private func handleScreenParametersChanged() {
        invalidateMonitorCaches()
        if isMonitorTopologyFrozen {
            scheduleThaw()
            return
        }
        applyMonitorTopology(refreshReason: NSApplication.didChangeScreenParametersNotification.rawValue)
        scheduleSettledRefresh()
    }

    private func handleSleep() {
        isSleeping = true
        freeze()
    }

    private func handleWake() {
        isSleeping = false
        scheduleThaw()
    }

    @objc private func screenDidLock(_ notification: Notification) {
        freeze()
    }

    @objc private func screenDidUnlock(_ notification: Notification) {
        scheduleThaw()
    }

    func thawIfPossible() {
        if thawTask == nil { scheduleThaw() }
    }

    private func freeze() {
        thawTask?.cancel()
        thawTask = nil
        screenChangeGeneration += 1
        freezeMonitorTopology()
    }

    private func scheduleThaw() {
        guard isMonitorTopologyFrozen else { return }
        thawTask?.cancel()
        thawTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 750_000_000)
            if Task.isCancelled { return }
            thawTask = nil
            if isSleeping || isScreenLocked || NSScreen.screens.isEmpty { return }
            unfreezeMonitorTopology()
            applyMonitorTopology(refreshReason: NSWorkspace.didWakeNotification.rawValue)
        }
    }

    private var isScreenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
    }

    private func applyMonitorTopology(refreshReason: String) {
        if TrayMenuModel.shared.isEnabled && isMonitorTopologyCurrent {
            Workspace.reconcileWorkspaceState()
        }
        refreshMonitorPolicy(refreshReason: refreshReason)
    }

    private func refreshMonitorPolicy(refreshReason: String) {
        guard isMonitorTopologyCurrent else { return }
        WorkspaceSidebarPanel.refreshAll()
        WindowTabStripPanelController.shared.refresh()
        if TrayMenuModel.shared.isEnabled {
            scheduleRefreshSession(.globalObserver(refreshReason))
        }
    }

    private func scheduleSettledRefresh() {
        screenChangeGeneration += 1
        let generation = screenChangeGeneration
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 750_000_000)
            guard generation == screenChangeGeneration else { return }
            refreshMonitorPolicy(refreshReason: "\(NSApplication.didChangeScreenParametersNotification.rawValue).settled")
        }
    }
}
