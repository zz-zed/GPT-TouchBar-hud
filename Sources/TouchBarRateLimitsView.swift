import AppKit
import QuartzCore

final class TouchBarRateLimitsView: NSView {
    private let taskTrace: DiagnosticTaskDisplayObserver
    private struct LayoutContent: Equatable {
        let badge: String?
        let appearance: TaskStatusAppearance
        let rowText: [String]
        let percentages: [Double?]
        let usageText: [String]
        let balance: String?
        let forecasts: Int?
        let forecastVisible: Bool
        let language: DisplayLanguage
    }
    private var renderedLayout: LayoutContent?
    private(set) var layoutUpdateCount = 0
    static var contentWidth: CGFloat { contentWidth(for: .current) }
    static func contentWidth(for language: DisplayLanguage) -> CGFloat { language == .english ? 460 : 600 }
    private let chatGPTIconView = NSImageView()
    private let taskBadge = NSTextField(labelWithString: "")
    private let messagesButton = TouchBarForecastButton(title: "", target: nil, action: nil)
    var onOpenMessages: (() -> Void)?
    private var currentContext = PresentationContext()
    private var currentState = RateLimitDisplayState.initial
    private var forecastIndicator = ForecastIndicatorPresentation()
    private var messageForecastCount: Int? { forecastIndicator.count }
    private var hasRunningTasks = false
    private var suspended = false
    private var itemVisibility: Bool?
    private var itemVisibilityObservation: NSKeyValueObservation?
    private var windowObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private static let breathingAnimationKey = "taskBadgeBreathing"
    private var widthConstraint: NSLayoutConstraint!
    private let rowViews = [BalancedRowView(), BalancedRowView()]
    private let usageLabels = [BalancedRowView.label(), BalancedRowView.label()]
    private let balanceTitle = BalancedRowView.label()
    private let balanceValue = BalancedRowView.label()
    private let usageDivider = NSBox()
    private let balanceDivider = NSBox()

    init(diagnostics: DiagnosticRecording = NoopDiagnosticRecorder(), consumer: DiagnosticTaskTraceConsumer = .touchBarResponder) {
        taskTrace = DiagnosticTaskDisplayObserver(diagnostics, surface: .touchBar, consumer: consumer)
        super.init(frame: .zero)
        configure()
        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in self?.updateTaskAnimation() }
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        if let accessibilityObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
        if let window {
            windowObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in self?.updateTaskAnimation() }
        }
        updateTaskAnimation()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateTaskAnimation()
    }

    func observeVisibility(of item: NSTouchBarItem) {
        itemVisibilityObservation = item.observe(\.isVisible, options: [.initial, .new]) { [weak self] item, _ in
            self?.setTouchBarItemVisible(item.isVisible)
        }
    }

    func setTouchBarItemVisible(_ visible: Bool) {
        itemVisibility = visible
        updateTaskAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateTaskAnimation()
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        updateTaskAnimation()
    }

    private func updateTaskAnimation() {
        guard let layer = taskBadge.layer else { return }
        let shouldAnimate = !suspended && hasRunningTasks && !isHiddenOrHasHiddenAncestor &&
            (itemVisibility ?? (window?.occlusionState.contains(.visible) == true)) &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard shouldAnimate else {
            layer.removeAnimation(forKey: Self.breathingAnimationKey)
            return
        }
        // Repeated status updates must not restart the cycle. Core Animation
        // drives the effect without a timer or repeated redraws of the quota rows.
        guard layer.animation(forKey: Self.breathingAnimationKey) == nil else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = 1.0
        animation.toValue = 0.45
        animation.duration = 1.2
        animation.autoreverses = true
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: Self.breathingAnimationKey)
    }

    func update(with state: RateLimitDisplayState, context: PresentationContext = PresentationContext()) {
        currentContext = context
        let language = context.language
        if forecastIndicator.language != language {
            forecastIndicator = ForecastIndicatorPresentation(count: forecastIndicator.count, available: forecastIndicator.available,
                cached: forecastIndicator.cached, language: language)
        }
        taskTrace.record(state, action: .received)
        currentState = state
        TaskPresentationTrace.record(state, surface: .touchBar, action: .renderRequested)
        let forecastAccessibilityLabel = forecastIndicator.accessibilityLabel
        messagesButton.toolTip = forecastAccessibilityLabel
        messagesButton.setAccessibilityLabel(forecastAccessibilityLabel)
        let status = state.displayedTaskStatus
        hasRunningTasks = status?.hasRunningTasks ?? false
        chatGPTIconView.setAccessibilityLabel(status?.label(language: language) ?? "ChatGPT")
        chatGPTIconView.toolTip = status?.detail(language: language) ?? "ChatGPT"
        updateTaskAnimation()

        var rows: [(String, String, String, Double?)] = []
        func add(_ meter: LimitMeter, _ title: String) {
            let date = meter.resetText(context: context).replacingOccurrences(of: " 重置", with: "")
            rows.append((title, meter.remainingText + (state.errorMessage == nil ? "" : "*"), date, meter.remainingPercent))
        }
        if let five = state.fiveHour { add(five, context.text("5 小时", "5h")) }
        else if let credits = state.resetCredits, credits.availableCount > 0 {
            rows.append((context.text("重置卡", "Reset"), context.text("\(credits.availableCount) 次", "\(credits.availableCount) left"), credits.expirationText(context: context).replacingOccurrences(of: " 到期", with: "").replacingOccurrences(of: "到期 ", with: ""), nil))
        }
        if let week = state.weekly { add(week, context.text("周限额", "Week")) }
        if rows.isEmpty && state.lastUpdated == nil {
            rows = [("5h", "--", context.text("重置 --", "Reset --"), 0), ("7d", "--", context.text("重置 --", "Reset --"), 0)]
        }
        let next = LayoutContent(badge: status?.badge, appearance: TaskStatusAppearance(status),
                                 rowText: rows.flatMap { [$0.0, $0.1, $0.2] }, percentages: rows.map { $0.3 },
                                 usageText: [state.tokenUsage?.yesterdayText(language: language) ?? context.text("昨日 --", "Yday --"),
                                             state.tokenUsage?.cumulativeText(language: language) ?? context.text("累计 --", "Total --")],
                                 balance: state.creditBalance?.displayText,
                                 forecasts: messagesButton.isHidden ? nil : messageForecastCount,
                                 forecastVisible: !messagesButton.isHidden,
                                 language: context.language)
        // Metadata can change without affecting text widths or bar geometry.
        let statusText = state.statusText(context: context)
        toolTip = statusText
        usageLabels.forEach { $0.toolTip = state.tokenUsage?.toolTip(context: context) }
        for (index, row) in rowViews.enumerated() where index < rows.count {
            row.toolTip = statusText
            row.date.toolTip = index == 0 && state.fiveHour == nil
                ? (state.resetCredits?.expirationText(context: context) ?? rows[index].2) : rows[index].2
        }
        defer {
            setAccessibilityLabel(([status?.label(language: language)].compactMap { $0 } + rows.map { "\($0.0) \($0.1) \($0.2)" } + usageLabels.map(\.stringValue) + (next.balance == nil ? [] : [balanceValue.stringValue]) + (messagesButton.isHidden ? [] : [messagesButton.title])).joined(separator: ", "))
        }
        guard next != renderedLayout else {
            taskTrace.record(state, action: .skipped, reason: .sameValueSuppressed)
            return
        }
        taskTrace.record(state, action: .renderRequested)
        renderedLayout = next
        layoutUpdateCount += 1
        taskBadge.stringValue = status?.badge ?? ""
        taskBadge.isHidden = status == nil
        taskBadge.frame.size.width = max(20, ceil(taskBadge.fittingSize.width))
        taskBadge.backgroundColor = next.appearance.color ?? .clear
        for index in rowViews.indices {
            let row = rowViews[index]
            row.isHidden = index >= rows.count
            if index < rows.count {
                let data = rows[index]
                row.update(title: data.0, value: data.1, date: data.2, percent: data.3, language: language)
                row.toolTip = state.statusText(context: context)
                if index == 0, state.fiveHour == nil, let credits = state.resetCredits {
                    row.date.toolTip = credits.expirationText(context: context)
                } else {
                    row.date.toolTip = data.2
                }
            }
        }
        usageLabels[0].stringValue = state.tokenUsage?.yesterdayText(language: language) ?? context.text("昨日 --", "Yday --")
        usageLabels[1].stringValue = state.tokenUsage?.cumulativeText(language: language) ?? context.text("累计 --", "Total --")
        usageLabels.forEach { $0.toolTip = state.tokenUsage?.toolTip(context: context) }
        balanceTitle.stringValue = context.text("点数", "Credits")
        balanceValue.stringValue = state.creditBalance?.displayText.replacingOccurrences(of: "还剩点数：", with: "") ?? ""
        let hasBalance = state.creditBalance != nil
        balanceTitle.isHidden = !hasBalance
        balanceValue.isHidden = !hasBalance
        balanceDivider.isHidden = !hasBalance
        balanceValue.toolTip = state.creditBalance?.displayText

        // Columns fit their visible content; both quota rows share the same widths.
        let visible = rowViews.filter { !$0.isHidden }
        let titleWidth = ceil(visible.map { $0.title.fittingSize.width }.max() ?? 0)
        let valueWidth = ceil(visible.map { $0.value.fittingSize.width }.max() ?? 0)
        let dateWidth = ceil(visible.map { $0.date.fittingSize.width }.max() ?? 0)
        let rowWidth = titleWidth + DesignTokens.progressWidth + valueWidth + dateWidth + DesignTokens.spacing * 3
        let rowX: CGFloat = taskBadge.isHidden ? 30 : max(30, taskBadge.frame.maxX + 6)
        for (index, row) in rowViews.enumerated() where !row.isHidden {
            row.frame = NSRect(x: rowX, y: visible.count == 1 ? 8 : (index == 0 ? 16 : 2), width: rowWidth, height: 13)
            row.arrange(titleWidth: titleWidth, valueWidth: valueWidth, dateWidth: dateWidth)
        }
        let usageX = rowX + (visible.isEmpty ? 0 : rowWidth + 8)
        usageDivider.frame = NSRect(x: usageX - 4, y: 3, width: 1, height: 24)
        let usageWidth = ceil(usageLabels.map { $0.fittingSize.width }.max() ?? 0)
        for index in usageLabels.indices {
            usageLabels[index].frame = NSRect(x: usageX + 3, y: index == 0 ? 16 : 2, width: usageWidth, height: 13)
        }
        var total = usageX + 3 + usageWidth
        if hasBalance {
            balanceDivider.frame = NSRect(x: total + 6, y: 3, width: 1, height: 24)
            let balanceWidth = ceil(max(balanceTitle.fittingSize.width, balanceValue.fittingSize.width))
            balanceTitle.frame = NSRect(x: total + 12, y: 16, width: balanceWidth, height: 13)
            balanceValue.frame = NSRect(x: total + 12, y: 2, width: balanceWidth, height: 13)
            total += 12 + balanceWidth
        }
        if !messagesButton.isHidden {
            let count = ResetForecastIndicator.countText(messageForecastCount)
            messagesButton.title = forecastIndicator.title
            var width = max(46, ceil(messagesButton.fittingSize.width))
            if total + 8 + width + 4 > Self.contentWidth(for: context.language) {
                messagesButton.title = forecastIndicator.shortTitle
                width = max(46, ceil(messagesButton.fittingSize.width))
            }
            if total + 8 + width + 4 > Self.contentWidth(for: context.language) {
                messagesButton.title = count
                width = max(46, ceil(messagesButton.fittingSize.width))
            }
            messagesButton.frame = NSRect(x: total + 8, y: 3, width: width, height: 24)
            total += 8 + width
        }
        // Borderless NSButton alignment can extend one point past its assigned
        // alignment rect on each side; keep that visible frame inside the item.
        widthConstraint.constant = ceil(total + 4)
        toolTip = state.statusText(context: context)
    }

    func updateMessages(_ presentation: ForecastIndicatorPresentation) {
        guard forecastIndicator != presentation else { return }
        forecastIndicator = presentation
        messagesButton.isHidden = !presentation.available
        messagesButton.hasForecasts = presentation.hasForecasts
        messagesButton.contentTintColor = presentation.hasForecasts ? DesignTokens.accent : NSColor(white: 0.55, alpha: 1)
        messagesButton.toolTip = presentation.toolTip
        messagesButton.setAccessibilityLabel(presentation.accessibilityLabel)
        update(with: currentState, context: PresentationContext(now: currentContext.now, language: presentation.language, calendar: currentContext.calendar))
    }
    func updateMessages(forecastCount: Int?, available: Bool) {
        updateMessages(ForecastIndicatorPresentation(count: forecastCount, available: available))
    }

    @objc private func messagesClicked() { onOpenMessages?() }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false
        widthConstraint = widthAnchor.constraint(equalToConstant: Self.contentWidth)
        NSLayoutConstraint.activate([widthConstraint, heightAnchor.constraint(equalToConstant: DesignTokens.touchBarHeight)])
        chatGPTIconView.image = Self.chatGPTIcon()
        chatGPTIconView.imageScaling = .scaleProportionallyUpOrDown
        chatGPTIconView.frame = NSRect(x: 0, y: 0, width: 24, height: 30)
        addSubview(chatGPTIconView)
        taskBadge.font = .systemFont(ofSize: 8, weight: .bold)
        taskBadge.textColor = .white
        taskBadge.alignment = .center
        taskBadge.drawsBackground = true
        taskBadge.wantsLayer = true
        taskBadge.layer?.cornerRadius = 4
        taskBadge.layer?.masksToBounds = true
        taskBadge.frame = NSRect(x: 4, y: 0, width: 20, height: 11)
        taskBadge.setAccessibilityIdentifier("touchbar.task-badge")
        addSubview(taskBadge)
        messagesButton.isHidden = true
        messagesButton.font = .systemFont(ofSize: 10, weight: .medium)
        messagesButton.image = ResetForecastIndicator.image()
        messagesButton.imagePosition = .imageLeft
        messagesButton.imageScaling = .scaleProportionallyDown
        messagesButton.contentTintColor = NSColor.white.withAlphaComponent(0.84)
        messagesButton.isBordered = false
        messagesButton.setButtonType(.momentaryChange)
        messagesButton.target = self
        messagesButton.action = #selector(messagesClicked)
        messagesButton.setAccessibilityIdentifier("touchbar.messages")
        addSubview(messagesButton)
        rowViews.forEach { addSubview($0) }
        usageLabels.forEach { addSubview($0) }
        addSubview(balanceTitle)
        addSubview(balanceValue)
        for divider in [usageDivider, balanceDivider] { divider.boxType = .separator; addSubview(divider) }
        update(with: .initial)
    }

    private static func chatGPTIcon() -> NSImage {
        let iconPaths = [
            "/Applications/ChatGPT.app/Contents/Resources/icon-chatgpt.png",
            "/Applications/ChatGPT.app/Contents/Resources/icon-chatgpt.icns",
            "/Applications/GPT.app/Contents/Resources/icon-chatgpt.png",
            "/Applications/GPT.app/Contents/Resources/icon-chatgpt.icns"
        ]

        for path in iconPaths {
            if let image = NSImage(contentsOfFile: path) {
                image.size = NSSize(width: 30, height: 30)
                return image
            }
        }

        let appPaths = ["/Applications/ChatGPT.app", "/Applications/GPT.app"]
        for path in appPaths where FileManager.default.fileExists(atPath: path) {
            let image = NSWorkspace.shared.icon(forFile: path)
            image.size = NSSize(width: 30, height: 30)
            return image
        }

        let bundledIconPath = Bundle.main.path(forResource: "AppIcon", ofType: "icns")
        let image = bundledIconPath.flatMap(NSImage.init(contentsOfFile:))
            ?? NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: "ChatGPT")
            ?? NSImage(size: NSSize(width: 30, height: 30))
        image.size = NSSize(width: 30, height: 30)
        return image
    }
}

// Keep the native button's hit testing, action and accessibility, but separate
// the quiet label from the count so emphasis occupies only an 18-point badge.
private final class TouchBarForecastButton: NSButton {
    var hasForecasts = false {
        didSet { if hasForecasts != oldValue { needsDisplay = true } }
    }
    private let labelFont = NSFont.systemFont(ofSize: 10, weight: .medium)
    private let countFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)

    private var parts: (label: String, count: String) {
        guard let space = title.lastIndex(of: " ") else { return ("", title) }
        return (String(title[..<space]), String(title[title.index(after: space)...]))
    }

    private var labelWidth: CGFloat {
        ceil((parts.label as NSString).size(withAttributes: [.font: labelFont]).width)
    }
    private var countWidth: CGFloat {
        max(18, ceil((parts.count as NSString).size(withAttributes: [.font: countFont]).width) + 8)
    }
    override var fittingSize: NSSize {
        NSSize(width: 3 + 18 + (parts.label.isEmpty ? 5 : 5 + labelWidth + 6) + countWidth + 3, height: 24)
    }

    override func draw(_ dirtyRect: NSRect) {
        if cell?.isHighlighted == true {
            NSColor.white.withAlphaComponent(0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
        }
        let foreground = hasForecasts ? DesignTokens.accent : NSColor(white: 0.55, alpha: 1)
        let iconRect = NSRect(x: 3, y: (bounds.height - 18) / 2, width: 18, height: 18)
        // Tint within an isolated layer so source-atop never touches the text.
        if let context = NSGraphicsContext.current?.cgContext {
            NSGraphicsContext.saveGraphicsState()
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            image?.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1,
                        respectFlipped: true, hints: nil)
            foreground.setFill()
            iconRect.fill(using: .sourceAtop)
            context.endTransparencyLayer()
            NSGraphicsContext.restoreGraphicsState()
        }
        let text = parts
        var x: CGFloat = 26
        if !text.label.isEmpty {
            drawText(text.label, font: labelFont, color: NSColor(white: 0.7, alpha: 1),
                     in: NSRect(x: x, y: 0, width: labelWidth, height: bounds.height))
            x += labelWidth + 6
        }
        let badge = NSRect(x: x, y: (bounds.height - 18) / 2, width: countWidth, height: 18)
        if hasForecasts {
            NSColor(calibratedRed: 0.07, green: 0.13, blue: 0.12, alpha: 1).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 5, yRadius: 5).fill()
        }
        drawText(text.count, font: countFont, color: foreground, in: badge)
    }

    private func drawText(_ text: String, font: NSFont, color: NSColor, in rect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
                               withAttributes: attributes)
    }
}

private final class BalancedRowView: NSView {
    let title = label()
    let value = label()
    let date = label()
    private let progress = BalancedProgressView()
    private let credit = label()

    static func label() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 10, weight: .bold)
        label.textColor = .white
        label.lineBreakMode = .byClipping
        return label
    }

    init() {
        super.init(frame: .zero)
        [title, value, date, progress, credit].forEach { addSubview($0) }
        title.textColor = .white
        date.textColor = .white
        credit.textColor = .white
        credit.font = .systemFont(ofSize: 10, weight: .bold)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(title: String, value: String, date: String, percent: Double?, language: DisplayLanguage = .current) {
        self.title.stringValue = title
        self.value.stringValue = value
        self.date.stringValue = date
        self.value.textColor = percent.map { $0 <= 20 ? .systemRed : .white } ?? .white
        progress.isHidden = percent == nil
        credit.isHidden = percent != nil
        credit.stringValue = language.text("可用", "Ready")
        progress.percent = percent ?? 0
    }

    func arrange(titleWidth: CGFloat, valueWidth: CGFloat, dateWidth: CGFloat) {
        title.frame = NSRect(x: 0, y: 0, width: titleWidth, height: 13)
        let progressX = titleWidth + DesignTokens.spacing
        progress.frame = NSRect(x: progressX, y: 4, width: DesignTokens.progressWidth, height: 5)
        credit.frame = NSRect(x: progressX, y: 0, width: DesignTokens.progressWidth, height: 13)
        let valueX = progressX + DesignTokens.progressWidth + DesignTokens.spacing
        value.frame = NSRect(x: valueX, y: 0, width: valueWidth, height: 13)
        date.frame = NSRect(x: valueX + valueWidth + DesignTokens.spacing, y: 0, width: dateWidth, height: 13)
    }
}

private final class BalancedProgressView: NSView {
    var percent: Double = 0 { didSet { if percent != oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.darkGray.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 2, yRadius: 2).fill()
        (percent <= 20 ? NSColor.systemRed : DesignTokens.accent).setFill()
        let width = bounds.width * max(0, min(100, percent)) / 100
        if width > 0 { NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: bounds.height), xRadius: 2, yRadius: 2).fill() }
    }
}
