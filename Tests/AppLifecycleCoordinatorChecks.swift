import AppKit

private final class LifecycleQuotaClient: RateLimitClient {
    var onRateLimitsUpdated: (() -> Void)?
    var onAccountUpdated: (() -> Void)?
    var onConnectionClosed: ((Error) -> Void)?
    var starts = 0
    var stops = 0
    func start(completion: @escaping (Result<Void, Error>) -> Void) { starts += 1; completion(.success(())) }
    func stop() { stops += 1 }
    func readAccountIdentity(completion: @escaping (Result<String?, Error>) -> Void) { completion(.success(nil)) }
    func readRateLimits(completion: @escaping (Result<GetAccountRateLimitsResponse, Error>) -> Void) {
        completion(.success(GetAccountRateLimitsResponse(rateLimits: RateLimitSnapshot(limitId: "codex", limitName: nil,
            primary: nil, secondary: nil, credits: nil), rateLimitsByLimitId: nil, rateLimitResetCredits: nil)))
    }
    func readTokenUsage(completion: @escaping (Result<AccountTokenUsageResponse, Error>) -> Void) {
        completion(.failure(CodexAppServerError.missingResult))
    }
}
final class LifecycleTouchPresenter: SystemTouchBarPresenting {
    var isAvailable = true
    var presentations = 0, dismissals = 0
    func present(_ touchBar: NSTouchBar) { presentations += 1 }
    func dismiss(_ touchBar: NSTouchBar) { dismissals += 1 }
}

/// Uses production coordinator and display dispatch with injected local clients and platform exit actions.
enum AppLifecycleCoordinatorChecks {
    static func run(_ check: (Bool, String) -> Void) {
        let suite = "LifecycleCoordinator." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: ResetNewsMonitor.enabledPreferenceKey)
        defaults.set(false, forKey: QuotaAlertMonitor.enabledPreferenceKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        let news = ResetNewsMonitor(repository: ResetNewsRepository(directory: directory), defaults: defaults)
        let updater = AppUpdater(session: URLSession(configuration: .ephemeral), preferences: AppUpdatePreferences(defaults: defaults),
            policy: .standard, now: Date.init, automaticChecksAvailable: false,
            notifications: AppUpdateNotificationController(defaults: defaults))
        var host = HostLifecycleSnapshot(hostIsRunning: true, codexIsRunning: true)
        var poll: (() -> Void)?
        let hostMonitor = HostLifecycleMonitor(notificationCenter: NotificationCenter(), runningStateProvider: { host },
            pollTimerFactory: { action in poll = action; return Timer(timeInterval: 3600, repeats: true) { _ in } })
        let client = LifecycleQuotaClient()
        let notifications = NotificationCenter()
        let presenter = LifecycleTouchPresenter()
        var restores: [DispatchWorkItem] = []
        let persistent = PersistentTouchBarController(presenter: presenter, hardware: .present, defaults: defaults,
                                                     notifications: notifications, enqueue: { restores.append($0) })
        let menu = StatusMenuController(touchBarHardware: .absent, appUpdater: updater)
        defer { NSStatusBar.system.removeStatusItem(menu.statusItem) }
        let display = AppDisplayCoordinator(menu: menu, persistentTouchBar: persistent)
        var canQuit = false, progressRequests = 0, terminations = 0, manualLocks = 0, displayStops = 0, submissions = 0
        display.onSnapshot = { _ in submissions += 1 }
        let lifecycle = AppLifecycleCoordinator(store: RateLimitStore(client: client), appUpdater: updater,
            taskMonitor: TaskMonitoringCoordinator(), hostMonitor: hostMonitor, resetNewsMonitor: news,
            quotaAlerts: QuotaAlertMonitor(defaults: defaults), persistentTouchBar: persistent,
            quitControl: .init(canQuit: { canQuit }, presentProgress: { progressRequests += 1 },
                terminate: { terminations += 1 }, markManualQuit: { manualLocks += 1 }))
        lifecycle.taskStatusEnabled = { false }
        lifecycle.onStopPresentation = { displayStops += 1; display.stop() }
        var workGates: [Bool] = []
        lifecycle.onWorkSuspended = { workGates.append($0) }
        func settle() {
            restores.forEach { $0.perform() }
            restores.removeAll()
        }
        lifecycle.start(initialPauses: [.screenLocked, .screenAsleep]); lifecycle.start()
        lifecycle.screensAsleep(false)
        settle()
        check(client.starts == 0 && presenter.presentations == 0 && persistent.presentNow(),
            "Starting while locked defers quota and presentation even after screen wake")
        lifecycle.screenLocked(false); lifecycle.screenLocked(false)
        settle()
        check(client.starts == 1 && lifecycle.acceptsCallbacks && presenter.presentations == 1, "Lifecycle starts host services once")
        lifecycle.didSleep()
        notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        settle()
        check(presenter.presentations == 1 && presenter.dismissals == 1, "Activation between system and display sleep cannot present")
        lifecycle.screensAsleep(true); lifecycle.didWake(); lifecycle.refreshQuota()
        settle()
        check(presenter.presentations == 1 && client.starts == 1, "System wake cannot override display sleep")
        lifecycle.screensAsleep(false); lifecycle.screensAsleep(false)
        settle()
        check(presenter.presentations == 2 && client.starts == 2, "A normal wake needs no unlock notification")
        lifecycle.screenLocked(true); lifecycle.screensAsleep(true); lifecycle.screensAsleep(false)
        notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        settle()
        check(presenter.presentations == 2 && presenter.dismissals == 2, "Screen wake does not clear lock")
        lifecycle.sessionInactive(true); lifecycle.screenLocked(false)
        check(persistent.presentNow() && presenter.presentations == 2, "Unlock cannot override an inactive session")
        lifecycle.sessionInactive(false); lifecycle.sessionInactive(false)
        settle()
        check(presenter.presentations == 3 && client.starts == 3 && workGates == [true, false, true, false, true, false],
              "Restoring the final gate resumes the work and display once")
        lifecycle.quit()
        check(lifecycle.state.runtimeRunning && displayStops == 0 && terminations == 0 && manualLocks == 0,
            "Denied manual quit leaves runtime and display active without a manual-quit lock")
        check(lifecycle.applicationShouldTerminate(NSApp) == .terminateCancel && progressRequests == 2,
            "Denied AppKit termination presents update progress and cancels before stopping")
        host = HostLifecycleSnapshot(hostIsRunning: false, codexIsRunning: false)
        poll?()
        check(lifecycle.state.runtimeRunning && displayStops == 0 && client.stops == 3 && presenter.dismissals == 3 && workGates.last == true && terminations == 0,
            "Denied host-exit quit retains the runtime and pauses host services during installation")
        check(!lifecycle.state.hostRunning && !lifecycle.state.codexRunning
            && !lifecycle.state.quotaAlertsAllowed && !lifecycle.state.resetNewsWorkEnabled,
            "Host and Codex facts still update and close their independent gates when exit is denied")
        display.renderDisplayState()
        check(submissions == 1 && progressRequests == 3, "Display remains usable while installation defers host exit")
        canQuit = true
        lifecycle.quit(reason: .update)
        check(!lifecycle.acceptsCallbacks && lifecycle.state.runtime == .stopped && displayStops == 1
            && client.stops == 3 && terminations == 1 && manualLocks == 1,
            "A later permitted update exit stops the runtime and display exactly once")
        lifecycle.stop(); lifecycle.didWake(); lifecycle.screenLocked(true); lifecycle.sessionInactive(true)
        host = HostLifecycleSnapshot(hostIsRunning: true, codexIsRunning: true)
        poll?(); display.renderDisplayState()
        check(client.starts == 3 && displayStops == 1 && submissions == 1 && !lifecycle.acceptsCallbacks,
            "Late host, wake, session and display callbacks cannot restart a stopped runtime")
    }
}
