import AppKit

/// Owns a bar independently of the HUD, key window and first responder.
final class PersistentTouchBarController: NSObject, NSTouchBarDelegate {
    private static let enabledKey = "persistentTouchBarEnabled"
    private static let limitsIdentifier = NSTouchBarItem.Identifier("io.github.zz-zed.GPTTouchBarHUD.persistent.limits")

    private let hardware: TouchBarHardware
    private let injectedPresenter: SystemTouchBarPresenting?
    private lazy var presenter = injectedPresenter ?? SystemTouchBarPresenter(diagnostics: diagnostics)
    private var interfaceFailed = false
    private let diagnostics: DiagnosticRecording
    private let taskTrace: DiagnosticTaskDisplayObserver
    private(set) var activity = TouchBarActivity()
    private var recordingState = DiagnosticTaskTraceState.disabled
    private var recordingStart = ProcessInfo.processInfo.systemUptime
    private var pendingReport: DispatchWorkItem?
    private var hasUnreportedActivity = false
    private let defaults: UserDefaults
    private let notifications: NotificationCenter
    private var activationObserver: NSObjectProtocol?
    private var pendingPresentation: DispatchWorkItem?
    private let enqueue: (DispatchWorkItem) -> Void
    private var isRunning = false
    private var blockedReason: DiagnosticDisplayReason?
    private var lastApplication: pid_t?
    private var hasPresented = false
    private var currentContext = PresentationContext()
    private var currentState = RateLimitDisplayState.initial
    private var limitsView: TouchBarRateLimitsView?
    private var forecastIndicator = ForecastIndicatorPresentation()
    var onOpenMessages: (() -> Void)? { didSet { limitsView?.onOpenMessages = onOpenMessages } }
    private lazy var quotaBar: NSTouchBar = {
        let bar = NSTouchBar()
        bar.delegate = self
        bar.defaultItemIdentifiers = [Self.limitsIdentifier, .flexibleSpace]
        return bar
    }()

    private(set) var isEnabled: Bool
    var isAvailable: Bool {
        guard hardware == .present, !interfaceFailed else { return false }
        // Keep the switch operable without loading the private presenter when disabled.
        guard isEnabled, isRunning, blockedReason == nil else { return true }
        guard presenter.isAvailable else { interfaceFailed = true; return false }
        return true
    }
    var usesSystemPresentation: Bool { isEnabled && isAvailable }

    init(
        presenter: SystemTouchBarPresenting? = nil,
        hardware: TouchBarHardware = .current,
        defaults: UserDefaults = .standard,
        notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        diagnostics: DiagnosticRecording = NoopDiagnosticRecorder(),
        enqueue: @escaping (DispatchWorkItem) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: $0) }
    ) {
        self.hardware = hardware
        self.enqueue = enqueue
        self.injectedPresenter = presenter
        self.diagnostics = diagnostics
        taskTrace = DiagnosticTaskDisplayObserver(diagnostics, surface: .touchBar, consumer: .touchBarPersistent)
        self.defaults = defaults
        self.notifications = notifications
        self.isEnabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        super.init()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        activationObserver = notifications.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
            let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.schedulePresentation(application: application?.processIdentifier)
        }
        presentNow()
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        dismiss(reason: .notRunning)
        if let activationObserver { notifications.removeObserver(activationObserver) }
        activationObserver = nil
        report()
    }

    /// The main lifecycle owns all pause reasons, including overlapping lock and sleep.
    func setBlocked(_ reason: DiagnosticDisplayReason?) {
        guard blockedReason != reason else { return }
        blockedReason = reason
        if let reason { dismiss(reason: reason) }
        else if isRunning { schedulePresentation() }
    }

    func setEnabled(_ enabled: Bool) {
        guard isEnabled != enabled else { return }
        isEnabled = enabled
        diagnostics.record(.display(surface: .touchBar, action: .mode, mode: enabled ? .touchBar : .disabled))
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled { presentNow() }
        else { dismiss(reason: .disabled) }
    }

    private var rejection: DiagnosticDisplayReason? {
        if let blockedReason { return blockedReason }
        guard isRunning else { return .notRunning }
        guard isEnabled else { return .disabled }
        guard hardware == .present else { return hardware == .absent ? .noHardware : .unknownHardware }
        return isAvailable ? nil : .interfaceUnavailable
    }

    /// Suspended clicks must not request focus through the responder chain.
    @discardableResult
    func presentNow() -> Bool {
        count { $0.triggers += 1 }
        cancelPending()
        return submit(application: NSWorkspace.shared.frontmostApplication?.processIdentifier)
    }

    private func submit(application: pid_t?) -> Bool {
        if let rejection { skip(rejection); return blockedReason != nil }
        limitsView?.update(with: currentState, context: currentContext)
        limitsView?.updateMessages(forecastIndicator)
        limitsView?.setSuspended(false)
        lastApplication = application
        hasPresented = true
        count { $0.calls += 1 }
        presenter.present(quotaBar)
        return true
    }

    func update(with state: RateLimitDisplayState, context: PresentationContext = PresentationContext()) {
        currentContext = context
        currentState = state
        if limitsView == nil || !hasPresented {
            taskTrace.record(state, action: .skipped,
                reason: !isEnabled ? .disabled : (!isAvailable ? .noInterface : (blockedReason != nil ? .sleeping : .notLoaded)))
        }
        if limitsView == nil { TaskPresentationTrace.record(state, surface: .touchBar, action: .notLoaded) }
        if hasPresented { limitsView?.update(with: state, context: context) }
    }
    func updateMessages(_ presentation: ForecastIndicatorPresentation) {
        forecastIndicator = presentation
        if hasPresented { limitsView?.updateMessages(presentation) }
    }
    func updateMessages(forecastCount: Int?, available: Bool) {
        updateMessages(ForecastIndicatorPresentation(count: forecastCount, available: available))
    }

    func touchBar(_ touchBar: NSTouchBar, makeItemForIdentifier identifier: NSTouchBarItem.Identifier) -> NSTouchBarItem? {
        guard identifier == Self.limitsIdentifier else { return nil }
        let view = TouchBarRateLimitsView(diagnostics: diagnostics, consumer: .touchBarPersistent)
        view.update(with: currentState, context: currentContext)
        view.onOpenMessages = onOpenMessages
        view.updateMessages(forecastIndicator)
        limitsView = view
        let item = NSCustomTouchBarItem(identifier: identifier)
        item.view = view
        view.setSuspended(!hasPresented)
        view.observeVisibility(of: item)
        return item
    }

    func schedulePresentation(application: pid_t? = nil) {
        count { $0.triggers += 1 }
        if let rejection { skip(rejection); return }
        if let application, application == lastApplication, hasPresented, pendingPresentation == nil {
            count { $0.merged += 1 }
            return
        }
        cancelPending()
        // Let the newly active app finish updating its responder chain first.
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingPresentation = nil
            _ = self.submit(application: application ?? NSWorkspace.shared.frontmostApplication?.processIdentifier)
        }
        pendingPresentation = work
        enqueue(work)
    }

    private func cancelPending(reason: DiagnosticDisplayReason? = nil) {
        guard let pendingPresentation else { return }
        pendingPresentation.cancel()
        self.pendingPresentation = nil
        if let reason { skip(reason) } else { count { $0.merged += 1 } }
    }

    private func dismiss(reason: DiagnosticDisplayReason) {
        cancelPending(reason: reason)
        limitsView?.setSuspended(true)
        guard hasPresented else { return }
        hasPresented = false
        lastApplication = nil
        count { $0.dismissals += 1 }
        presenter.dismiss(quotaBar)
    }

    private func skip(_ reason: DiagnosticDisplayReason) {
        count {
            $0.skipped += 1
            $0.lastSkip = reason
            $0.lastSkipMilliseconds = $0.elapsedMilliseconds
        }
    }

    private func count(_ update: (inout TouchBarActivity) -> Void) {
        let gate = diagnostics.taskTraceState
        let now = ProcessInfo.processInfo.systemUptime
        if gate != recordingState {
            recordingState = gate
            recordingStart = now
            activity = TouchBarActivity()
            hasUnreportedActivity = false
            pendingReport?.cancel()
            pendingReport = nil
        }
        guard gate.enabled else { return }
        activity.elapsedMilliseconds = UInt64(max(0, now - recordingStart) * 1000)
        update(&activity)
        hasUnreportedActivity = true
        guard pendingReport == nil else { return }
        let report = DispatchWorkItem { [weak self] in self?.report() }
        pendingReport = report
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: report)
    }

    private func report() {
        pendingReport?.cancel()
        pendingReport = nil
        guard hasUnreportedActivity, recordingState == diagnostics.taskTraceState else { return }
        hasUnreportedActivity = false
        diagnostics.record(.touchBarActivity(activity), expectedGeneration: recordingState.generation)
    }

    deinit {
        pendingReport?.cancel()
        pendingPresentation?.cancel()
        if let activationObserver { notifications.removeObserver(activationObserver) }
    }
}
