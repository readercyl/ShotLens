import AppKit
import CoreGraphics

enum OverlayGeometry {
    static func resultFrame(
        screenshotPixelSize: CGSize,
        screenPosition: CGPoint,
        displayScale: CGFloat
    ) -> CGRect {
        let scale = max(displayScale, 1.0)
        let imageSize = CGSize(
            width: screenshotPixelSize.width / scale,
            height: screenshotPixelSize.height / scale
        )
        return CGRect(origin: screenPosition, size: imageSize)
    }

    static func displayRect(
        forPixelRect pixelRect: CGRect,
        screenshotPixelSize: CGSize,
        displayBounds: CGRect
    ) -> CGRect {
        guard screenshotPixelSize.width > 0,
              screenshotPixelSize.height > 0,
              displayBounds.width > 0,
              displayBounds.height > 0 else {
            return .zero
        }
        return CGRect(
            x: displayBounds.minX + pixelRect.minX / screenshotPixelSize.width * displayBounds.width,
            y: displayBounds.minY + pixelRect.minY / screenshotPixelSize.height * displayBounds.height,
            width: pixelRect.width / screenshotPixelSize.width * displayBounds.width,
            height: pixelRect.height / screenshotPixelSize.height * displayBounds.height
        )
    }
}

enum OverlayStatusGeometry {
    static func preferredSize(
        titleWidth: CGFloat,
        detailWidth: CGFloat,
        actionWidth: CGFloat?,
        hasDetail: Bool
    ) -> CGSize {
        let textWidth = min(220, max(titleWidth, detailWidth))
        let buttonWidth = actionWidth ?? 0
        let gap: CGFloat = actionWidth == nil ? 0 : 8
        return CGSize(
            width: min(max(76, ceil(textWidth) + 22 + buttonWidth + gap), 320),
            height: hasDetail ? 50 : 32
        )
    }

    static func textRect(in bounds: CGRect, actionFrame: CGRect?) -> CGRect {
        let maxX = actionFrame.map { $0.minX - 8 } ?? bounds.maxX
        return CGRect(x: 11, y: 0, width: max(1, maxX - 11), height: bounds.height)
    }
}

/// 原位翻译结果层：选区内显示截图与译文，选区外点击即结束本次截图。
final class OverlayWindow: NSObject, NSWindowDelegate {
    var onDismiss: (() -> Void)?
    var onRetry: (() -> Void)?
    var onRetranslate: (() -> Void)?

    fileprivate static let backdropLevel = NSWindow.Level.screenSaver
    fileprivate static let resultLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
    fileprivate static let controlLevel = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
    fileprivate static let fullscreenOverlayBehavior: NSWindow.CollectionBehavior = [
        .canJoinAllSpaces,
        .fullScreenAuxiliary,
        .stationary,
        .ignoresCycle
    ]

    private var resultWindow: OverlayResultWindow?
    private var statusWindow: OverlayStatusWindow?
    private var saveWindow: OverlaySaveWindow?
    private var pinWindow: OverlayPinWindow?
    private var backdropWindows: [OverlayBackdropWindow] = []
    private var contentView: OverlayContentView?
    private var outsideClickMonitor: Any?
    private var didDismiss = false
    private var isShowingTranslation = true
    private var isPinned = false
    private var isRetranslating = false
    private var retranslateHint = "重新翻译"
    private var controlPhase: OverlayControlPhase = .processing
    private var translationStatusMessage = "翻译完成"
    var translationStartedUptime: TimeInterval = ProcessInfo.processInfo.systemUptime

    func show(
        croppedScreenshot: CGImage,
        in selection: CGRect,
        displayScale: CGFloat
    ) {
        let scale = max(displayScale, 1.0)
        let windowRect = selection

        backdropWindows = makeBackdropWindows()
        startOutsideClickMonitor()

        let window = OverlayResultWindow(
            contentRect: windowRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = Self.resultLevel
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = Self.fullscreenOverlayBehavior
        window.delegate = self
        window.onCancel = { [weak self] in
            self?.dismiss()
        }

        let contentView = OverlayContentView(frame: NSRect(origin: .zero, size: windowRect.size))
        contentView.screenshot = croppedScreenshot
        contentView.displayScale = scale
        window.contentView = contentView

        let statusWindow = OverlayStatusWindow(anchorRect: windowRect)
        statusWindow.setMessage("正在识别")

        let pinWindow = OverlayPinWindow(anchorRect: windowRect)
        pinWindow.setScreenshot(croppedScreenshot)
        pinWindow.onTogglePin = { [weak self] in self?.togglePinned() }

        self.resultWindow = window
        self.statusWindow = statusWindow
        self.pinWindow = pinWindow
        self.contentView = contentView

        window.addChildWindow(statusWindow, ordered: .above)
        window.addChildWindow(pinWindow, ordered: .above)

        backdropWindows.forEach { $0.orderFrontRegardless() }
        window.orderFrontRegardless()
        // 浮层需要接收 Esc：之前从未 makeKey，keyDown 分支实际不可达
        if window.canBecomeKey {
            window.makeKey()
        }
        statusWindow.orderFrontRegardless()
        pinWindow.orderFrontRegardless()
    }

    @MainActor
    func setProcessing(_ message: String) {
        controlPhase = .processing
        isShowingTranslation = true
        contentView?.setTranslatedBlocks([])
        contentView?.setDisplayMode(.translation)
        statusWindow?.setMessage(message.shortStatusText)
        closeSaveWindow()
        applyControlVisibility()
    }

    @MainActor
    func setTranslationProgress(
        _ blocks: [TranslatedBlock],
        completedCount: Int,
        totalCount: Int
    ) {
        guard !blocks.isEmpty else { return }
        let renderStartedAt = ProcessInfo.processInfo.systemUptime
        controlPhase = .processing
        isShowingTranslation = true
        contentView?.setTranslatedBlocks(blocks)
        contentView?.setDisplayMode(.translation)
        statusWindow?.setMessage("正在翻译 \(completedCount)/\(totalCount)")
        applyControlVisibility()
        ShotLensLogger.event(
            "overlay_progress_scheduled",
            stage: "render",
            outcome: "success",
            fields: [
                "completed_count": String(completedCount),
                "total_count": String(totalCount),
                "duration_ms": String(max(0, Int((ProcessInfo.processInfo.systemUptime - renderStartedAt) * 1_000)))
            ]
        )
    }

    @MainActor
    func prewarmBackgroundPatches(for blocks: [TextBlock]) {
        contentView?.prewarmBackgroundPatches(for: blocks)
    }

    @MainActor
    func setRetranslateHint(_ hint: String) {
        retranslateHint = hint
        saveWindow?.setRetranslateHint(hint)
    }

    @discardableResult
    @MainActor
    func setTranslatedBlocks(
        _ blocks: [TranslatedBlock],
        completedCount: Int,
        totalCount: Int
    ) -> Int {
        let renderStartedAt = ProcessInfo.processInfo.systemUptime
        controlPhase = .success
        isRetranslating = false
        isShowingTranslation = true
        translationStatusMessage = completedCount < totalCount
            ? "已完成 \(completedCount)/\(totalCount)"
            : "翻译完成"
        contentView?.setTranslatedBlocks(blocks)
        contentView?.setDisplayMode(.translation)
        contentView?.displayIfNeeded()
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - translationStartedUptime)
        translationStatusMessage += String(format: "  %.1fs", elapsed)
        setToggleStatus(message: translationStatusMessage)
        return max(0, Int((ProcessInfo.processInfo.systemUptime - renderStartedAt) * 1_000))
    }

    @MainActor
    func setFailure(
        _ presentation: PipelineFailurePresentation,
        keepsCurrentTranslation: Bool = false
    ) {
        controlPhase = .failure
        isRetranslating = false
        isShowingTranslation = true
        if !keepsCurrentTranslation {
            contentView?.setTranslatedBlocks([])
        }
        contentView?.setDisplayMode(.translation)
        closeSaveWindow()
        if let actionTitle = presentation.actionTitle {
            statusWindow?.setFailure(
                title: presentation.title,
                detail: presentation.detail,
                actionTitle: actionTitle
            ) { [weak self] in
                self?.translationStartedUptime = ProcessInfo.processInfo.systemUptime
                self?.onRetry?()
            }
        } else {
            statusWindow?.setFailure(
                title: presentation.title,
                detail: presentation.detail,
                actionTitle: nil,
                onAction: nil
            )
        }
        applyControlVisibility()
    }

    @MainActor
    func requestDismiss() {
        dismiss()
    }

    private func makeBackdropWindows() -> [OverlayBackdropWindow] {
        NSScreen.screens.map { screen in
            let window = OverlayBackdropWindow(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            window.level = Self.backdropLevel
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            window.hasShadow = false
            window.animationBehavior = .none
            window.isReleasedWhenClosed = false
            window.collectionBehavior = Self.fullscreenOverlayBehavior
            window.onCancel = { [weak self] in
                self?.dismiss()
            }
            let view = OverlayBackdropView(frame: NSRect(origin: .zero, size: screen.frame.size))
            view.onClose = { [weak self] in
                self?.dismissFromOutsideClick()
            }
            window.contentView = view
            return window
        }
    }

    private func startOutsideClickMonitor() {
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, let resultWindow = self.resultWindow else { return }
                let mouseLocation = NSEvent.mouseLocation
                if resultWindow.frame.contains(mouseLocation) {
                    return
                }
                if self.statusWindow?.frame.contains(mouseLocation) == true {
                    return
                }
                if self.saveWindow?.frame.contains(mouseLocation) == true {
                    return
                }
                if self.pinWindow?.frame.contains(mouseLocation) == true {
                    return
                }
                self.dismissFromOutsideClick()
            }
        }
    }

    private func dismiss() {
        resultWindow?.close()
        if resultWindow == nil {
            closeBackdropWindows()
            finishDismiss()
        }
    }

    private func dismissFromOutsideClick() {
        guard !isPinned else { return }
        dismiss()
    }

    private func togglePinned() {
        isPinned.toggle()
        pinWindow?.setPinned(isPinned)
        if !isPinned {
            rebindControlWindows()
        }
        syncControlWindows()
        applyControlVisibility()
    }

    @MainActor
    private func beginRetranslation() {
        guard !isRetranslating else { return }
        isRetranslating = true
        translationStartedUptime = ProcessInfo.processInfo.systemUptime
        setProcessing(retranslateHint == "大模型精译" ? "正在云端精译..." : "正在重新翻译...")
        onRetranslate?()
    }

    func windowWillClose(_ notification: Notification) {
        if let resultWindow {
            if let statusWindow { resultWindow.removeChildWindow(statusWindow) }
            if let saveWindow { resultWindow.removeChildWindow(saveWindow) }
            if let pinWindow { resultWindow.removeChildWindow(pinWindow) }
        }
        resultWindow = nil
        statusWindow?.close()
        statusWindow = nil
        saveWindow?.close()
        saveWindow = nil
        pinWindow?.close()
        pinWindow = nil
        contentView = nil
        closeBackdropWindows()
        finishDismiss()
    }

    private func closeBackdropWindows() {
        let windows = backdropWindows
        backdropWindows = []
        windows.forEach { $0.close() }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
    }

    private func closeSaveWindow() {
        if let saveWindow {
            resultWindow?.removeChildWindow(saveWindow)
            saveWindow.close()
        }
        saveWindow = nil
    }

    private func finishDismiss() {
        guard !didDismiss else { return }
        didDismiss = true
        let callback = onDismiss
        onDismiss = nil
        onRetry = nil
        onRetranslate = nil
        callback?()
    }

    func windowDidMove(_ notification: Notification) {
        syncControlWindows()
    }

    private func syncControlWindows() {
        guard let resultWindow else { return }
        statusWindow?.syncAnchorRect(resultWindow.frame)
        if let statusWindow {
            saveWindow?.syncStatusFrame(statusWindow.frame)
        }
        pinWindow?.syncAnchorRect(resultWindow.frame)
    }

    /// orderOut/orderFront 在 pin 切换后可能让 AppKit 保留可见窗口但丢失有效的
    /// child-window 绑定；unpin 时重新挂回父窗，再做一次绝对位置校正。
    private func rebindControlWindows() {
        guard let resultWindow else { return }
        if let statusWindow {
            resultWindow.removeChildWindow(statusWindow)
            resultWindow.addChildWindow(statusWindow, ordered: .above)
        }
        if let saveWindow {
            resultWindow.removeChildWindow(saveWindow)
            resultWindow.addChildWindow(saveWindow, ordered: .above)
        }
        if let pinWindow {
            resultWindow.removeChildWindow(pinWindow)
            resultWindow.addChildWindow(pinWindow, ordered: .above)
        }
    }

    @MainActor
    private func toggleOriginalAndTranslation() {
        isShowingTranslation.toggle()
        if isShowingTranslation {
            contentView?.setDisplayMode(.translation)
            setToggleStatus(message: translationStatusMessage)
        } else {
            contentView?.setDisplayMode(.original)
            setToggleStatus(message: "显示原文")
        }
    }

    @MainActor
    private func copyCurrentSnapshotToClipboard() {
        guard let contentView,
              let image = contentView.renderToImage() else {
            return
        }
        Task { @MainActor in
            await ClipboardManager().copyImageToClipboard(image: image)
            ShotLensLogger.event("overlay_snapshot_copied", stage: "clipboard", outcome: "success")
            dismiss()
        }
    }

    @MainActor
    private func copyTranslatedTextToClipboard() {
        guard let contentView else { return }
        let text = contentView.translatedBlocks
            .map(\.translatedText)
            .joined(separator: "\n")
        ClipboardManager().copyTextToClipboard(text)
        setToggleStatus(message: "已复制译文")
    }

    @MainActor
    private func setToggleStatus(message: String) {
        statusWindow?.setToggle(
            message: message,
            toggleTitle: isShowingTranslation ? "显示原文" : "显示翻译",
            onToggle: { [weak self] in self?.toggleOriginalAndTranslation() }
        )
        showSaveWindow()
        applyControlVisibility()
    }

    private func applyControlVisibility() {
        let visibility = OverlayControlVisibility.resolve(phase: controlPhase, pinned: isPinned)
        if visibility.statusVisible {
            statusWindow?.orderFrontRegardless()
        } else {
            statusWindow?.orderOut(nil)
        }
        if visibility.actionsVisible {
            saveWindow?.orderFrontRegardless()
        } else {
            saveWindow?.orderOut(nil)
        }
        pinWindow?.orderFrontRegardless()
    }

    @MainActor
    private func showSaveWindow() {
        guard let statusWindow else { return }
        if let saveWindow {
            saveWindow.updateStatusFrame(statusWindow.frame)
            saveWindow.orderFrontRegardless()
            return
        }
        let window = OverlaySaveWindow(statusFrame: statusWindow.frame)
        window.setRetranslateHint(retranslateHint)
        window.onCopyText = { [weak self] in
            self?.copyTranslatedTextToClipboard()
        }
        window.onSave = { [weak self] in
            self?.copyCurrentSnapshotToClipboard()
        }
        window.onRetranslate = { [weak self] in
            self?.beginRetranslation()
        }
        resultWindow?.addChildWindow(window, ordered: .above)
        saveWindow = window
        window.orderFrontRegardless()
    }
}

private final class OverlayToolbarWindow: NSPanel {
    var onToggleMode: (() -> Void)? {
        didSet { toolbarView.onToggleMode = onToggleMode }
    }
    var onCopyText: (() -> Void)? {
        didSet { toolbarView.onCopyText = onCopyText }
    }
    var onCopyImage: (() -> Void)? {
        didSet { toolbarView.onCopyImage = onCopyImage }
    }
    var onRetranslate: (() -> Void)? {
        didSet { toolbarView.onRetranslate = onRetranslate }
    }
    var onRetry: (() -> Void)? {
        didSet { toolbarView.onRetry = onRetry }
    }

    private var anchorRect: CGRect
    private let toolbarView = OverlayToolbarView(frame: CGRect(x: 0, y: 0, width: 160, height: 34))

    init(anchorRect: CGRect) {
        self.anchorRect = anchorRect
        super.init(
            contentRect: Self.frame(for: anchorRect, size: toolbarView.preferredSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = OverlayWindow.controlLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = OverlayWindow.fullscreenOverlayBehavior
        contentView = toolbarView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setProcessing(_ message: String) {
        toolbarView.setProcessing(message)
        updateFrame()
    }

    func setFailure(message: String) {
        toolbarView.setFailure(message: message)
        updateFrame()
        orderFrontRegardless()
    }

    func setSuccess(showingTranslation: Bool, message: String) {
        toolbarView.setSuccess(showingTranslation: showingTranslation, message: message)
        updateFrame()
        orderFrontRegardless()
    }

    func showFeedback(_ message: String) {
        toolbarView.showFeedback(message)
        updateFrame()
    }

    private func updateFrame() {
        let size = toolbarView.preferredSize
        toolbarView.frame = CGRect(origin: .zero, size: size)
        setFrame(Self.frame(for: anchorRect, size: size), display: true)
    }

    private static func frame(for anchorRect: CGRect, size: CGSize) -> CGRect {
        let gap: CGFloat = 8
        let screenFrame = NSScreen.screens.first { $0.frame.intersects(anchorRect) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? anchorRect
        let safeFrame = screenFrame.insetBy(dx: 8, dy: 8)
        let candidates = [
            CGRect(x: anchorRect.midX - size.width / 2, y: anchorRect.minY - gap - size.height, width: size.width, height: size.height),
            CGRect(x: anchorRect.midX - size.width / 2, y: anchorRect.maxY + gap, width: size.width, height: size.height),
            CGRect(x: anchorRect.maxX + gap, y: anchorRect.maxY - size.height, width: size.width, height: size.height),
            CGRect(x: anchorRect.minX - gap - size.width, y: anchorRect.maxY - size.height, width: size.width, height: size.height)
        ]
        return candidates.first(where: { safeFrame.contains($0) }) ?? CGRect(
            x: min(max(anchorRect.midX - size.width / 2, safeFrame.minX), safeFrame.maxX - size.width),
            y: min(max(anchorRect.minY - gap - size.height, safeFrame.minY), safeFrame.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }
}

private final class OverlayToolbarStatusLabel: NSView {
    var text = "" { didSet { needsDisplay = true } }
    var font = NSFont.systemFont(ofSize: 12, weight: .medium) { didSet { needsDisplay = true } }
    var textColor: NSColor = .labelColor { didSet { needsDisplay = true } }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        guard !text.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor
        ]
        let size = (text as NSString).size(withAttributes: attributes)
        let point = CGPoint(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2
        )
        (text as NSString).draw(at: point, withAttributes: attributes)
    }
}

enum OverlayToolbarGeometry {
    static let height: CGFloat = 34
    static let minimumMessageWidth: CGFloat = 66
    static let messageHorizontalPadding: CGFloat = 16
    static let messageToButtonsGap: CGFloat = 8
    static let buttonSize: CGFloat = 28
    static let buttonGap: CGFloat = 6
    static let trailingPadding: CGFloat = 8

    static func messageWidth(
        for text: String,
        font: NSFont = .systemFont(ofSize: 12, weight: .medium)
    ) -> CGFloat {
        let measured = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        return max(minimumMessageWidth, measured + messageHorizontalPadding)
    }

    static func preferredSize(for text: String) -> CGSize {
        let buttonsWidth = buttonSize * 4 + buttonGap * 3
        return CGSize(
            width: messageWidth(for: text) + messageToButtonsGap + buttonsWidth + trailingPadding,
            height: height
        )
    }

    static func frames(for text: String) -> (message: CGRect, buttons: [CGRect], separatorX: CGFloat) {
        let message = CGRect(
            x: 8,
            y: 0,
            width: messageWidth(for: text),
            height: height
        )
        let buttonsStart = message.maxX + messageToButtonsGap
        let buttons = (0..<4).map { index in
            CGRect(
                x: buttonsStart + CGFloat(index) * (buttonSize + buttonGap),
                y: 3,
                width: buttonSize,
                height: buttonSize
            )
        }
        return (message, buttons, message.maxX + messageToButtonsGap / 2)
    }

    static func timeColor(for text: String) -> NSColor {
        guard let match = text.range(of: #"[0-9]+(?:\.[0-9]+)?s\s*$"#, options: .regularExpression),
              let seconds = Double(text[match].trimmingCharacters(in: .whitespaces).dropLast()) else {
            return .labelColor
        }
        if seconds <= 5 { return .systemGreen }
        if seconds <= 10 { return .systemYellow }
        return .systemRed
    }
}

private final class OverlayToolbarView: NSView {
    var onToggleMode: (() -> Void)? {
        didSet { modeButton.onClick = onToggleMode }
    }
    var onCopyText: (() -> Void)? {
        didSet { copyButton.onClick = onCopyText }
    }
    var onCopyImage: (() -> Void)? {
        didSet { copyImageButton.onClick = onCopyImage }
    }
    var onRetranslate: (() -> Void)? {
        didSet { retranslateButton.onClick = { [weak self] in self?.performRetranslateOrRetry() } }
    }
    var onRetry: (() -> Void)?

    private enum State {
        case processing(String)
        case failure(String)
        case success(showingTranslation: Bool, message: String)
    }

    private var state: State = .processing("正在识别")
    private let modeButton = OverlayToolbarIconButton(symbolName: "eye", label: "显示原文")
    private let copyButton = OverlayToolbarIconButton(symbolName: "doc.on.doc", label: "复制译文")
    private let retranslateButton = OverlayToolbarIconButton(symbolName: "arrow.clockwise", label: "重新翻译")
    private let copyImageButton = OverlayToolbarIconButton(symbolName: "photo.on.rectangle", label: "复制截图")
    private let messageLabel = OverlayToolbarStatusLabel()
    private var feedbackReset: DispatchWorkItem?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    var preferredSize: CGSize {
        OverlayToolbarGeometry.preferredSize(for: messageLabel.text)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        modeButton.onClick = onToggleMode
        copyButton.onClick = onCopyText
        retranslateButton.onClick = { [weak self] in self?.performRetranslateOrRetry() }
        copyImageButton.onClick = onCopyImage
        addSubview(modeButton)
        addSubview(copyButton)
        addSubview(retranslateButton)
        addSubview(copyImageButton)
        addSubview(messageLabel)
        updateStateVisibility()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setProcessing(_ message: String) {
        state = .processing(message)
        updateStateVisibility()
    }

    func setFailure(message: String) {
        state = .failure(message)
        updateStateVisibility()
    }

    func setSuccess(showingTranslation: Bool, message: String) {
        feedbackReset?.cancel()
        state = .success(showingTranslation: showingTranslation, message: message)
        updateStateVisibility()
    }

    func showFeedback(_ message: String) {
        guard case .success(let showingTranslation, _) = state else { return }
        feedbackReset?.cancel()
        state = .success(showingTranslation: showingTranslation, message: message)
        updateStateVisibility()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  case .success(let currentMode, _) = self.state else { return }
            self.state = .success(showingTranslation: currentMode, message: "已翻译")
            self.updateStateVisibility()
        }
        feedbackReset = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1, execute: workItem)
    }

    override func layout() {
        super.layout()
        switch state {
        case .success(let showingTranslation, _):
            modeButton.symbolName = showingTranslation ? "eye" : "character"
            modeButton.label = showingTranslation ? "显示原文" : "显示翻译"
        case .processing, .failure:
            break
        }
        let frames = OverlayToolbarGeometry.frames(for: messageLabel.text)
        messageLabel.frame = frames.message
        modeButton.frame = frames.buttons[0]
        copyButton.frame = frames.buttons[1]
        retranslateButton.frame = frames.buttons[2]
        copyImageButton.frame = frames.buttons[3]
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.withAlphaComponent(0.94).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 9, yRadius: 9).fill()
        NSColor.separatorColor.withAlphaComponent(0.8).setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        border.lineWidth = 1
        border.stroke()
        NSColor.separatorColor.withAlphaComponent(0.7).setStroke()
        let separator = NSBezierPath()
        let separatorX = OverlayToolbarGeometry.frames(for: messageLabel.text).separatorX
        separator.move(to: CGPoint(x: separatorX, y: 7))
        separator.line(to: CGPoint(x: separatorX, y: bounds.maxY - 7))
        separator.lineWidth = 1
        separator.stroke()
    }

    private func updateStateVisibility() {
        modeButton.isHidden = false
        copyButton.isHidden = false
        retranslateButton.isHidden = false
        copyImageButton.isHidden = false
        messageLabel.isHidden = false

        switch state {
        case .success(_, let message):
            messageLabel.text = message
            messageLabel.textColor = OverlayToolbarGeometry.timeColor(for: message)
            modeButton.isEnabled = true
            copyButton.isEnabled = true
            retranslateButton.isEnabled = true
            copyImageButton.isEnabled = true
            retranslateButton.label = "重新翻译"
        case .processing(let message):
            messageLabel.text = message
            messageLabel.textColor = .labelColor
            modeButton.isEnabled = false
            copyButton.isEnabled = false
            retranslateButton.isEnabled = false
            copyImageButton.isEnabled = false
            retranslateButton.label = "重新翻译"
        case .failure(let message):
            messageLabel.text = message
            messageLabel.textColor = .labelColor
            modeButton.isEnabled = false
            copyButton.isEnabled = false
            retranslateButton.isEnabled = true
            copyImageButton.isEnabled = false
            retranslateButton.label = "重试"
        }
        needsLayout = true
        needsDisplay = true
    }

    private func performRetranslateOrRetry() {
        switch state {
        case .failure:
            onRetry?()
        case .success:
            onRetranslate?()
        case .processing:
            break
        }
    }
}

private final class OverlayToolbarIconButton: NSControl {
    var symbolName: String { didSet { needsDisplay = true } }
    var label: String {
        didSet {
            toolTip = label
            setAccessibilityLabel(label)
            needsDisplay = true
        }
    }
    var onClick: (() -> Void)?
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    init(symbolName: String, label: String) {
        self.symbolName = symbolName
        self.label = label
        super.init(frame: .zero)
        toolTip = label
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isPressed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.isPressed = false
            self.onClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        if isPressed || (isHovered && isEnabled) {
            NSColor.labelColor.withAlphaComponent(isPressed ? 0.18 : 0.1).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        guard let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?.withSymbolConfiguration(
            .init(pointSize: 14, weight: .medium)
        ) else { return }
        let size = image.size
        image.draw(
            in: CGRect(
            x: floor((bounds.width - size.width) / 2),
            y: floor((bounds.height - size.height) / 2),
            width: size.width,
            height: size.height
            ),
            from: .zero,
            operation: .sourceOver,
            fraction: isEnabled ? 1 : 0.32,
            respectFlipped: true,
            hints: nil
        )
    }
}

private final class OverlayToolbarTextButton: NSControl {
    let title: String
    var onClick: (() -> Void)?

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
        toolTip = title
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.labelColor
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attrs)
    }
    override func mouseDown(with event: NSEvent) { onClick?() }
}

private final class OverlayToolbarMenuTarget: NSObject {
    private let action: () -> Void
    init(_ action: @escaping () -> Void) { self.action = action }
    @objc func invoke(_ sender: Any?) { action() }
}

private final class OverlayPinWindow: NSPanel {
    var onTogglePin: (() -> Void)?

    private var anchorRect: CGRect
    private let pinButton = OverlayPinButton(frame: CGRect(x: 0, y: 0, width: 28, height: 28))

    init(anchorRect: CGRect) {
        self.anchorRect = anchorRect
        super.init(
            contentRect: Self.frame(for: anchorRect),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = OverlayWindow.controlLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = OverlayWindow.fullscreenOverlayBehavior
        pinButton.toolTip = "钉住浮框"
        pinButton.setAccessibilityRole(.button)
        pinButton.setAccessibilityLabel("钉住浮框")
        pinButton.onClick = { [weak self] in self?.onTogglePin?() }
        contentView = pinButton
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func setPinned(_ pinned: Bool) {
        pinButton.isPinned = pinned
    }

    func setScreenshot(_ screenshot: CGImage) {
        let sampleRect = CGRect(
            x: max(0, CGFloat(screenshot.width) - 36),
            y: 4,
            width: min(36, CGFloat(screenshot.width)),
            height: min(36, CGFloat(screenshot.height))
        )
        pinButton.symbolColor = OverlayPinAppearance.usesDarkSymbol(
            backgroundLuminance: screenshot.averageLuminance(in: sampleRect)
        ) ? .black : .white
    }

    func syncAnchorRect(_ rect: CGRect) {
        anchorRect = rect
        let target = Self.frame(for: rect)
        if abs(target.minX - frame.minX) > 0.5 || abs(target.minY - frame.minY) > 0.5 {
            setFrameOrigin(target.origin)
        }
    }

    private static func frame(for anchorRect: CGRect) -> CGRect {
        let size = CGSize(width: 28, height: 28)
        let gap: CGFloat = 8
        let screenFrame = NSScreen.screens.first { $0.frame.intersects(anchorRect) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? anchorRect
        let candidates = [
            CGRect(x: anchorRect.maxX + gap, y: anchorRect.maxY - size.height, width: size.width, height: size.height),
            CGRect(x: anchorRect.minX - gap - size.width, y: anchorRect.maxY - size.height, width: size.width, height: size.height),
            CGRect(x: anchorRect.maxX - size.width, y: anchorRect.maxY + gap, width: size.width, height: size.height),
            CGRect(x: anchorRect.maxX - size.width, y: anchorRect.minY - gap - size.height, width: size.width, height: size.height)
        ]
        let safeFrame = screenFrame.insetBy(dx: 8, dy: 8)
        return candidates.first(where: { safeFrame.contains($0) }) ?? CGRect(
            x: min(max(anchorRect.maxX + gap, safeFrame.minX), safeFrame.maxX - size.width),
            y: min(max(anchorRect.maxY - size.height, safeFrame.minY), safeFrame.maxY - size.height),
            width: size.width,
            height: size.height
        )
    }
}

private final class OverlayStatusWindow: NSPanel {
    private var anchorRect: CGRect
    private let statusView: StatusContentView

    init(anchorRect: CGRect) {
        self.anchorRect = anchorRect
        self.statusView = StatusContentView(frame: CGRect(x: 0, y: 0, width: 76, height: 28))
        super.init(
            contentRect: CGRect(origin: anchorRect.origin, size: statusView.bounds.size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = OverlayWindow.controlLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        collectionBehavior = OverlayWindow.fullscreenOverlayBehavior
        contentView = statusView
    }

    override var canBecomeKey: Bool { true }

    func setMessage(_ message: String) {
        ignoresMouseEvents = true
        statusView.setMessage(message)
        let size = statusView.preferredSize
        statusView.frame = CGRect(origin: .zero, size: size)
        setFrame(statusFrame(size: size), display: true)
    }

    func setFailure(
        title: String,
        detail: String,
        actionTitle: String?,
        onAction: (() -> Void)?
    ) {
        ignoresMouseEvents = actionTitle == nil
        statusView.setFailure(title: title, detail: detail, actionTitle: actionTitle, onAction: onAction)
        let size = statusView.preferredSize
        statusView.frame = CGRect(origin: .zero, size: size)
        setFrame(statusFrame(size: size), display: true)
        orderFrontRegardless()
    }

    func setToggle(
        message: String,
        toggleTitle: String,
        onToggle: @escaping () -> Void
    ) {
        ignoresMouseEvents = false
        statusView.setToggle(
            message: message,
            toggleTitle: toggleTitle,
            onToggle: onToggle
        )
        let size = statusView.preferredSize
        statusView.frame = CGRect(origin: .zero, size: size)
        setFrame(statusFrame(size: size), display: true)
        orderFrontRegardless()
    }

    func updateAnchorRect(_ rect: CGRect) {
        anchorRect = rect
        let size = statusView.preferredSize
        setFrame(statusFrame(size: size), display: true)
    }

    func syncAnchorRect(_ rect: CGRect) {
        anchorRect = rect
        let target = statusFrame(size: frame.size)
        if abs(target.minX - frame.minX) > 0.5 || abs(target.minY - frame.minY) > 0.5 {
            setFrameOrigin(target.origin)
        }
    }

    private func statusFrame(size: CGSize) -> CGRect {
        let gap: CGFloat = 8
        let screenFrame = NSScreen.screens.first { $0.frame.intersects(anchorRect) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? anchorRect
        let x = min(max(anchorRect.midX - size.width / 2, screenFrame.minX + 8), screenFrame.maxX - size.width - 8)
        let yBelow = anchorRect.minY - gap - size.height
        let y = yBelow >= screenFrame.minY
            ? yBelow
            : min(screenFrame.maxY - size.height - 8, anchorRect.maxY + gap)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

private final class OverlaySaveWindow: NSPanel {
    var onCopyText: (() -> Void)? {
        didSet { saveView.onCopyText = onCopyText }
    }

    var onSave: (() -> Void)? {
        didSet { saveView.onSave = onSave }
    }

    var onRetranslate: (() -> Void)? {
        didSet { saveView.onRetranslate = onRetranslate }
    }

    private let saveView = StatusActionButtonsView(frame: CGRect(x: 0, y: 0, width: 100, height: 28))

    init(statusFrame: CGRect) {
        super.init(
            contentRect: Self.frame(for: statusFrame),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = OverlayWindow.controlLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        ignoresMouseEvents = false
        collectionBehavior = OverlayWindow.fullscreenOverlayBehavior
        contentView = saveView
    }

    override var canBecomeKey: Bool { true }

    func setRetranslateHint(_ hint: String) {
        saveView.setRetranslateHint(hint)
    }

    func updateStatusFrame(_ statusFrame: CGRect) {
        setFrame(Self.frame(for: statusFrame), display: true)
    }

    func syncStatusFrame(_ statusFrame: CGRect) {
        let target = Self.frame(for: statusFrame)
        if abs(target.minX - frame.minX) > 0.5 || abs(target.minY - frame.minY) > 0.5 {
            setFrameOrigin(target.origin)
        }
    }

    private static func frame(for statusFrame: CGRect) -> CGRect {
        let gap: CGFloat = 8
        let size = CGSize(width: 100, height: 28)
        let screenFrame = NSScreen.screens.first { $0.frame.intersects(statusFrame) }?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? statusFrame
        let preferredX = statusFrame.maxX + gap
        let fallbackX = statusFrame.minX - gap - size.width
        let x = preferredX + size.width <= screenFrame.maxX - 8
            ? preferredX
            : max(screenFrame.minX + 8, fallbackX)
        let y = min(max(statusFrame.midY - size.height / 2, screenFrame.minY + 8), screenFrame.maxY - size.height - 8)
        return CGRect(origin: CGPoint(x: x, y: y), size: size)
    }
}

private final class StatusContentView: NSView {
    private var title = ""
    private var detail: String?
    private let retryButton = StatusRetryButton()

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var preferredSize: CGSize {
        let titleWidth = (title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium)
        ]).width
        let detailWidth = ((detail ?? "") as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 11)
        ]).width
        return OverlayStatusGeometry.preferredSize(
            titleWidth: titleWidth,
            detailWidth: detailWidth,
            actionWidth: retryButton.isHidden ? nil : retryButton.preferredWidth,
            hasDetail: detail?.isEmpty == false
        )
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        retryButton.isHidden = true
        addSubview(retryButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setMessage(_ message: String) {
        title = message
        detail = nil
        retryButton.isHidden = true
        retryButton.isEnabled = false
        retryButton.onClick = nil
        needsLayout = true
        needsDisplay = true
    }

    func setFailure(
        title: String,
        detail: String,
        actionTitle: String?,
        onAction: (() -> Void)?
    ) {
        self.title = title
        self.detail = detail
        retryButton.title = actionTitle ?? ""
        retryButton.isHidden = actionTitle == nil
        retryButton.isEnabled = actionTitle != nil
        retryButton.onClick = onAction
        needsLayout = true
        needsDisplay = true
    }

    func setToggle(
        message: String,
        toggleTitle: String,
        onToggle: @escaping () -> Void
    ) {
        title = message
        detail = nil
        retryButton.title = toggleTitle
        retryButton.isHidden = false
        retryButton.isEnabled = true
        retryButton.onClick = onToggle
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        if !retryButton.isHidden {
            let width = retryButton.preferredWidth
            retryButton.frame = NSRect(x: bounds.maxX - width - 8, y: (bounds.height - 28) / 2, width: width, height: 28)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.62).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
            .paragraphStyle: singleLineParagraphStyle
        ]
        let textRect = OverlayStatusGeometry.textRect(
            in: bounds,
            actionFrame: retryButton.isHidden ? nil : retryButton.frame
        )
        if let detail, !detail.isEmpty {
            (title as NSString).draw(in: CGRect(x: textRect.minX, y: 8, width: textRect.width, height: 17), withAttributes: titleAttributes)
            let detailAttributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11),
                .foregroundColor: NSColor.white.withAlphaComponent(0.76),
                .paragraphStyle: singleLineParagraphStyle
            ]
            (detail as NSString).draw(in: CGRect(x: textRect.minX, y: 27, width: textRect.width, height: 15), withAttributes: detailAttributes)
        } else {
            let titleSize = (title as NSString).size(withAttributes: titleAttributes)
            (title as NSString).draw(
                in: CGRect(x: textRect.minX, y: bounds.midY - titleSize.height / 2, width: textRect.width, height: titleSize.height + 1),
                withAttributes: titleAttributes
            )
        }
    }

    private var singleLineParagraphStyle: NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return style
    }
}

private final class StatusRetryButton: NSControl {
    var title = "重新翻译" {
        didSet {
            toolTip = title
            setAccessibilityLabel(title)
            needsDisplay = true
        }
    }
    var onClick: (() -> Void)?
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityRole(.button)
        focusRingType = .default
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.white.withAlphaComponent(isEnabled ? (isPressed ? 0.28 : (isHovered ? 0.22 : 0.16)) : 0.08).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(isEnabled ? 1 : 0.5)
        ]
        let size = (title as NSString).size(withAttributes: attrs)
        (title as NSString).draw(
            at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2),
            withAttributes: attrs
        )
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        window?.makeFirstResponder(self)
        isPressed = true
    }

    override func mouseUp(with event: NSEvent) {
        guard isPressed else { return }
        isPressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) {
            performAction()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            performAction()
            return
        }
        super.keyDown(with: event)
    }

    private func performAction() {
        guard isEnabled else { return }
        isEnabled = false
        needsDisplay = true
        onClick?()
    }

}

private final class StatusActionButtonsView: NSView {
    var onCopyText: (() -> Void)? {
        didSet { copyTextButton.onCopyText = onCopyText }
    }

    var onSave: (() -> Void)? {
        didSet { saveButton.onSave = onSave }
    }

    var onRetranslate: (() -> Void)? {
        didSet { retranslateButton.onRetranslate = onRetranslate }
    }

    private let copyTextButton = StatusCopyTextButton(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
    private let retranslateButton = StatusRetranslateButton(frame: CGRect(x: 36, y: 0, width: 28, height: 28))
    private let saveButton = StatusSaveButton(frame: CGRect(x: 72, y: 0, width: 28, height: 28))

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        copyTextButton.toolTip = "复制译文"
        retranslateButton.toolTip = "重新翻译"
        saveButton.toolTip = "复制截图"
        copyTextButton.setAccessibilityRole(.button)
        copyTextButton.setAccessibilityLabel("复制译文")
        retranslateButton.setAccessibilityRole(.button)
        retranslateButton.setAccessibilityLabel("重新翻译")
        saveButton.setAccessibilityRole(.button)
        saveButton.setAccessibilityLabel("复制截图")
        addSubview(copyTextButton)
        addSubview(retranslateButton)
        addSubview(saveButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setRetranslateHint(_ hint: String) {
        retranslateButton.toolTip = hint
        retranslateButton.setAccessibilityLabel(hint)
    }

    override func layout() {
        super.layout()
        copyTextButton.frame = CGRect(x: 0, y: 0, width: 28, height: 28)
        retranslateButton.frame = CGRect(x: 36, y: 0, width: 28, height: 28)
        saveButton.frame = CGRect(x: bounds.maxX - 28, y: 0, width: 28, height: 28)
    }
}

private final class StatusRetranslateButton: NSControl {
    var onRetranslate: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.58).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        let text = "↻" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: CGPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2), withAttributes: attributes)
    }

    override func mouseDown(with event: NSEvent) { onRetranslate?() }
}

private final class StatusCopyTextButton: NSControl {
    var onCopyText: (() -> Void)?

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.58).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        drawCopyIcon()
    }

    private func drawCopyIcon() {
        NSColor.white.setStroke()
        let back = NSBezierPath(roundedRect: CGRect(x: bounds.midX - 5, y: bounds.midY - 3, width: 9, height: 10), xRadius: 2, yRadius: 2)
        back.lineWidth = 1.7
        back.stroke()
        let front = NSBezierPath(roundedRect: CGRect(x: bounds.midX - 2, y: bounds.midY - 6, width: 9, height: 10), xRadius: 2, yRadius: 2)
        front.lineWidth = 1.7
        front.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        onCopyText?()
    }
}

private final class StatusSaveButton: NSControl {
    var onSave: (() -> Void)?

    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    var preferredWidth: CGFloat { 24 }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.58).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        drawSaveIcon()
    }

    private func drawSaveIcon() {
        let path = NSBezierPath()
        path.lineWidth = 2
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: NSPoint(x: bounds.midX - 5, y: bounds.midY - 1))
        path.line(to: NSPoint(x: bounds.midX - 1.5, y: bounds.midY - 4))
        path.line(to: NSPoint(x: bounds.midX + 6, y: bounds.midY + 5))
        NSColor.white.setStroke()
        path.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        onSave?()
    }
}

private extension StatusRetryButton {
    var preferredWidth: CGFloat {
        max(46, min(78, ceil((title as NSString).size(withAttributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium)
        ]).width) + 18))
    }
}

private final class OverlayResultWindow: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class OverlayBackdropWindow: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class OverlayBackdropView: NSView {
    var onClose: (() -> Void)?

    override var isOpaque: Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        onClose?()
    }
}

struct OverlayTranslationLayoutItem {
    let block: TranslatedBlock
    let displayRect: CGRect
}

struct OverlayTranslationFlow {
    let items: [OverlayTranslationLayoutItem]
    let sourceBounds: CGRect
    let layoutRect: CGRect

    var text: String {
        items
            .map { $0.block.translatedText.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

enum OverlayTranslationRenderMode: Equatable {
    case anchored
    case structured
}

/// 将“翻译单元”和“最终排版区域”分离。
/// OCR 语义块仍然保留用于上下文、阅读顺序和背景恢复，但译文不再被原始矩形锁死。
enum OverlayTranslationLayout {
    static func normalizedFontSize(for item: OverlayTranslationLayoutItem, among items: [OverlayTranslationLayoutItem]) -> CGFloat {
        let style = item.block.original.visualStyle
        let size = style.estimatedFontSize
        guard size > 0 else { return size }
        let related = items.filter { other in
            let candidate = other.block.original.visualStyle
            guard candidate.estimatedFontSize > 0 else { return false }
            return abs(item.displayRect.minX - other.displayRect.minX) <= max(12, item.displayRect.height)
        }.map { $0.block.original.visualStyle.estimatedFontSize }.sorted()
        guard related.count >= 3 else { return size }
        let median = related[related.count / 2]
        guard size >= median * 0.70, size <= median * 1.25 else { return size }
        return median
    }
    static func renderMode(
        for items: [OverlayTranslationLayoutItem],
        canvas: CGRect
    ) -> OverlayTranslationRenderMode {
        return .anchored
    }

    static func anchoredRects(
        for items: [OverlayTranslationLayoutItem],
        canvas: CGRect,
        padding: CGFloat = 16,
        obstacles: [CGRect] = []
    ) -> [CGRect] {
        let horizontalPadding: CGFloat = 0
        let verticalPadding: CGFloat = 0
        let contentRect = canvas.insetBy(
            dx: horizontalPadding,
            dy: verticalPadding
        )
        let ordered = items.sorted(by: readingOrder)
        let barrierRects = ordered.map(\.displayRect) + obstacles
        return ordered.map { item in
            let source = item.displayRect
            let otherRects = barrierRects.filter { candidate in
                let isSameBlock = abs(candidate.minX - source.minX) < 2
                    && abs(candidate.minY - source.minY) < 2
                    && abs(candidate.width - source.width) < 2
                    && abs(candidate.height - source.height) < 2
                return !isSameBlock
            }
            let sameRow = otherRects
                .filter {
                    guard $0.minX > source.minX else { return false }
                    let overlap = max(
                        0,
                        min($0.maxY, source.maxY)
                            - max($0.minY, source.minY)
                    )
                    let minHeight = max(1, min($0.height, source.height))
                    let aligned = overlap / minHeight >= 0.35
                        || abs($0.midY - source.midY) <= max(4, minHeight * 0.35)
                    return aligned
                }
                .min { $0.minX < $1.minX }
            let right = sameRow.map { $0.minX - 8 } ?? contentRect.maxX
            let nextRow = otherRects
                .filter {
                    $0.minY >= source.maxY - 2
                        && $0.midY > source.maxY
                        && $0.maxX > source.minX
                        && $0.minX < source.maxX
                }
                .min { $0.minY < $1.minY }
            let bottom = nextRow.map { $0.minY - 8 } ?? contentRect.maxY
            let left = max(contentRect.minX, source.minX)
            let top = max(contentRect.minY, source.minY)
            let rightEdge = min(contentRect.maxX, max(source.maxX, right))
            let bottomEdge = min(contentRect.maxY, max(source.maxY, bottom))
            return CGRect(
                x: left,
                y: top,
                width: max(2, rightEdge - left),
                height: max(2, bottomEdge - top)
            )
        }
    }

    static func makeFlows(
        items: [OverlayTranslationLayoutItem],
        canvas: CGRect,
        padding: CGFloat = 16
    ) -> [OverlayTranslationFlow] {
        let readableItems = items
            .filter { $0.displayRect.width > 0 && $0.displayRect.height > 0 && !$0.block.translatedText.isEmpty }
            .sorted(by: readingOrder)
        guard !readableItems.isEmpty, canvas.width > 0, canvas.height > 0 else { return [] }

        var regions: [Region] = []
        for item in readableItems {
            if let index = regions.indices.first(where: { regions[$0].accepts(item.displayRect, canvas: canvas) }) {
                regions[index].append(item)
            } else {
                regions.append(Region(item: item))
            }
        }

        let contentRect = canvas.insetBy(
            dx: min(max(0, padding), max(0, canvas.width / 2 - 1)),
            dy: min(max(0, padding), max(0, canvas.height / 2 - 1))
        )
        let orderedRegions = regions.sorted { lhs, rhs in
            if abs(lhs.sourceBounds.minY - rhs.sourceBounds.minY) > 8 {
                return lhs.sourceBounds.minY < rhs.sourceBounds.minY
            }
            return lhs.sourceBounds.minX < rhs.sourceBounds.minX
        }
        let bands = makeBands(from: orderedRegions)
        var flows: [OverlayTranslationFlow] = []
        for bandIndex in bands.indices {
            let band = bands[bandIndex]
            // 保留视觉区域的原始 y 锚点，只压缩区域之间过大的空隙；
            // 不再把第一块强行吸到结果窗顶部，也不把标签行垂直拉伸到整窗。
            let top = min(
                contentRect.maxY - 2,
                max(contentRect.minY, band.sourceBounds.minY - 4)
            )
            let bottom: CGFloat
            if bandIndex == bands.index(before: bands.endIndex) {
                bottom = contentRect.maxY
            } else {
                let nextTop = bands[bandIndex + 1].sourceBounds.minY - 8
                bottom = min(contentRect.maxY, max(top + 2, nextTop))
            }
            let bandRect = CGRect(
                x: contentRect.minX,
                y: min(top, bottom),
                width: contentRect.width,
                height: max(2, abs(bottom - top))
            )
            let horizontalRegions = band.regions.sorted { $0.sourceBounds.minX < $1.sourceBounds.minX }
            let usesFullWidth = horizontalRegions.count == 1
            let horizontalSlots = usesFullWidth
                ? horizontalRegions.map { _ in bandRect }
                : slots(for: horizontalRegions, in: bandRect)
            for (index, region) in horizontalRegions.enumerated() {
                flows.append(OverlayTranslationFlow(
                    items: region.items.sorted(by: readingOrder),
                    sourceBounds: region.sourceBounds,
                    layoutRect: horizontalSlots[index]
                ))
            }
        }
        return flows
    }

    private static func readingOrder(
        _ lhs: OverlayTranslationLayoutItem,
        _ rhs: OverlayTranslationLayoutItem
    ) -> Bool {
        if abs(lhs.displayRect.minY - rhs.displayRect.minY) > 6 {
            return lhs.displayRect.minY < rhs.displayRect.minY
        }
        return lhs.displayRect.minX < rhs.displayRect.minX
    }

    private static func horizontalBoundary(
        between lhs: CGRect,
        and rhs: CGRect
    ) -> CGFloat {
        if lhs.maxX <= rhs.minX {
            return (lhs.maxX + rhs.minX) / 2
        }
        return (lhs.midX + rhs.midX) / 2
    }

    private static func slots(
        for regions: [Region],
        in rect: CGRect
    ) -> [CGRect] {
        regions.indices.map { index in
            let left: CGFloat = index == regions.startIndex
                ? rect.minX
                : horizontalBoundary(
                    between: regions[index - 1].sourceBounds,
                    and: regions[index].sourceBounds
                )
            let right: CGFloat = index == regions.index(before: regions.endIndex)
                ? rect.maxX
                : horizontalBoundary(
                    between: regions[index].sourceBounds,
                    and: regions[index + 1].sourceBounds
                )
            let safeLeft = max(rect.minX, min(left + 8, rect.maxX - 2))
            let safeRight = min(rect.maxX, max(right - 8, safeLeft + 2))
            return CGRect(
                x: safeLeft,
                y: rect.minY,
                width: max(2, safeRight - safeLeft),
                height: rect.height
            )
        }
    }

    private static func makeBands(from regions: [Region]) -> [Band] {
        var bands: [Band] = []
        for region in regions {
            if let index = bands.indices.last,
               bands[index].canAppend(region) {
                bands[index].append(region)
            } else {
                bands.append(Band(region: region))
            }
        }
        return bands
    }

    private struct Region {
        let id = UUID()
        var items: [OverlayTranslationLayoutItem]
        var sourceBounds: CGRect
        var referenceLeft: CGFloat
        var referenceHeight: CGFloat

        init(item: OverlayTranslationLayoutItem) {
            items = [item]
            sourceBounds = item.displayRect
            referenceLeft = item.displayRect.minX
            referenceHeight = item.displayRect.height
        }

        mutating func append(_ item: OverlayTranslationLayoutItem) {
            items.append(item)
            sourceBounds = sourceBounds.union(item.displayRect)
            referenceLeft = (referenceLeft * CGFloat(items.count - 1) + item.displayRect.minX) / CGFloat(items.count)
            referenceHeight = (referenceHeight * CGFloat(items.count - 1) + item.displayRect.height) / CGFloat(items.count)
        }

        func accepts(_ rect: CGRect, canvas _: CGRect) -> Bool {
            let verticalGap = rect.minY >= sourceBounds.maxY
                ? rect.minY - sourceBounds.maxY
                : sourceBounds.minY - rect.maxY
            let verticallyRelated = verticalGap <= max(18, referenceHeight * 1.25)
            guard verticallyRelated else { return false }

            let tolerance = max(32, referenceHeight * 2)
            let leftAligned = abs(rect.minX - referenceLeft) <= tolerance
            let overlap = max(0, min(sourceBounds.maxX, rect.maxX) - max(sourceBounds.minX, rect.minX))
            let overlapRatio = overlap / max(1, min(sourceBounds.width, rect.width))
            return leftAligned || overlapRatio >= 0.25
        }
    }

    private struct Band {
        var regions: [Region]
        var sourceBounds: CGRect

        init(region: Region) {
            regions = [region]
            sourceBounds = region.sourceBounds
        }

        mutating func append(_ region: Region) {
            regions.append(region)
            sourceBounds = sourceBounds.union(region.sourceBounds)
        }

        func canAppend(_ region: Region) -> Bool {
            let gap = region.sourceBounds.minY >= sourceBounds.maxY
                ? region.sourceBounds.minY - sourceBounds.maxY
                : sourceBounds.minY - region.sourceBounds.maxY
            let referenceHeight = max(1, min(sourceBounds.height, region.sourceBounds.height))
            return gap <= max(18, referenceHeight * 1.25)
        }
    }
}

struct OverlayTranslationTextMeasurement {
    let font: NSFont
    let requiredSize: CGSize
    let availableSize: CGSize

    var fits: Bool {
        requiredSize.width <= availableSize.width + 0.75
            && requiredSize.height <= availableSize.height + 0.75
    }
}

enum OverlayTranslationTextFit {
    static func measure(
        text: String,
        in rect: CGRect,
        targetSize: CGFloat,
        paragraphStyle: NSParagraphStyle,
        minimumSize: CGFloat = 0.25
    ) -> OverlayTranslationTextMeasurement {
        let width = max(1, rect.width)
        let height = max(1, rect.height)
        var low = max(0.25, minimumSize)
        var high = max(targetSize, low)
        var best = low

        func font(_ size: CGFloat) -> NSFont {
            .systemFont(ofSize: size, weight: .regular)
        }

        let targetFont = font(targetSize)
        if text.boundingSize(font: targetFont, width: width, paragraphStyle: paragraphStyle).height <= height + 0.5 {
            let required = text.boundingSize(font: targetFont, width: width, paragraphStyle: paragraphStyle)
            return OverlayTranslationTextMeasurement(
                font: targetFont,
                requiredSize: required,
                availableSize: CGSize(width: width, height: height)
            )
        }

        while high - low > 0.15 {
            let size = (low + high) / 2
            let candidate = font(size)
            let required = text.boundingSize(font: candidate, width: width, paragraphStyle: paragraphStyle)
            if required.height <= height + 0.5 {
                best = size
                low = size
            } else {
                high = size
            }
        }

        let fittedFont = font(best)
        return OverlayTranslationTextMeasurement(
            font: fittedFont,
            requiredSize: text.boundingSize(font: fittedFont, width: width, paragraphStyle: paragraphStyle),
            availableSize: CGSize(width: width, height: height)
        )
    }
}

private struct OverlayBackgroundCacheKey: Hashable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    init(_ rect: CGRect) {
        x = Int((rect.minX * 10).rounded())
        y = Int((rect.minY * 10).rounded())
        width = Int((rect.width * 10).rounded())
        height = Int((rect.height * 10).rounded())
    }
}

final class OverlayContentView: NSView {
    var screenshot: CGImage? {
        didSet {
            restoredBackgroundCache.removeAll(keepingCapacity: true)
            missingBackgroundCache.removeAll(keepingCapacity: true)
            sampledColorCache.removeAll(keepingCapacity: true)
            overflowLogCache.removeAll(keepingCapacity: true)
            semanticBlockPixelRects = []
            needsDisplay = true
        }
    }
    var displayScale: CGFloat = 1.0
    var translatedBlocks: [TranslatedBlock] = []
    private var semanticBlockPixelRects: [CGRect] = []
    private var displayMode: OverlayDisplayMode = .translation
    private var restoredBackgroundCache: [OverlayBackgroundCacheKey: CGImage] = [:]
    private var missingBackgroundCache: Set<OverlayBackgroundCacheKey> = []
    private var sampledColorCache: [OverlayBackgroundCacheKey: NSColor] = [:]
    private var overflowLogCache: Set<OverlayBackgroundCacheKey> = []

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var mouseDownCanMoveWindow: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setupControls()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTranslatedBlocks(_ blocks: [TranslatedBlock]) {
        translatedBlocks = blocks
        overflowLogCache.removeAll(keepingCapacity: true)
        needsDisplay = true
    }

    /// 在翻译网络/推理等待期间，提前在后台线程并行计算文字区域的背景修复补丁，
    /// 译文到达后 `draw(_:)` 直接命中缓存，将主线程渲染耗时压至 1–3 ms。
    func prewarmBackgroundPatches(for blocks: [TextBlock]) {
        semanticBlockPixelRects = blocks.map(\.boundingBox)
        guard let screenshot, !blocks.isEmpty else { return }
        let targets: [(OverlayBackgroundCacheKey, CGRect, TextBlockVisualStyle)] = blocks.compactMap { block in
            let key = OverlayBackgroundCacheKey(block.boundingBox)
            guard restoredBackgroundCache[key] == nil, !missingBackgroundCache.contains(key) else {
                return nil
            }
            return (key, block.boundingBox, block.visualStyle)
        }
        guard !targets.isEmpty else { return }
        Task.detached(priority: .userInitiated) { [weak self, screenshot] in
            var computed: [(OverlayBackgroundCacheKey, CGImage?)] = []
            computed.reserveCapacity(targets.count)
            for (key, rect, style) in targets {
                if Task.isCancelled { return }
                let patch = OverlayTextBackgroundRestorer.restoredPatch(
                    from: screenshot,
                    pixelRect: rect,
                    sourceStyle: style
                )
                computed.append((key, patch))
            }
            let finalComputed = computed
            await MainActor.run { [weak self] in
                guard let self, self.screenshot === screenshot else { return }
                for (key, patch) in finalComputed {
                    if let patch {
                        self.restoredBackgroundCache[key] = patch
                    } else {
                        self.missingBackgroundCache.insert(key)
                    }
                }
            }
        }
    }

    fileprivate func setDisplayMode(_ mode: OverlayDisplayMode) {
        displayMode = mode
        needsDisplay = true
    }

    private func setupControls() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    override func layout() {
        super.layout()
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        if let screenshot {
            NSImage(cgImage: screenshot, size: bounds.size).draw(in: bounds)
        }

        drawTranslations()
    }

    private func drawTranslations() {
        guard displayMode == .translation, !translatedBlocks.isEmpty else { return }

        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .left
        paragraphStyle.lineBreakMode = .byCharWrapping
        paragraphStyle.lineSpacing = 0
        paragraphStyle.paragraphSpacing = 8

        guard let screenshot else { return }
        let screenshotSize = CGSize(width: screenshot.width, height: screenshot.height)
        let sortedBlocks = translatedBlocks.sorted {
            let lhs = $0.original.boundingBox
            let rhs = $1.original.boundingBox
            if abs(lhs.minY - rhs.minY) > 6 {
                return lhs.minY < rhs.minY
            }
            return lhs.minX < rhs.minX
        }
        let layoutItems = sortedBlocks.compactMap { block -> OverlayTranslationLayoutItem? in
            guard block.translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
                != block.original.text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            let displayRect = OverlayGeometry.displayRect(
                forPixelRect: block.original.boundingBox,
                screenshotPixelSize: screenshotSize,
                displayBounds: bounds
            ).intersection(bounds)
            guard displayRect.width > 0, displayRect.height > 0 else { return nil }
            return OverlayTranslationLayoutItem(block: block, displayRect: displayRect)
        }
        guard !layoutItems.isEmpty else { return }

        for item in layoutItems {
            restoreBackground(
                for: item.block,
                screenshotSize: screenshotSize,
                displayRect: item.displayRect
            )
        }

        let renderMode = OverlayTranslationLayout.renderMode(for: layoutItems, canvas: bounds)
        if renderMode == .anchored {
            let obstacleRects = semanticBlockPixelRects.compactMap { pixelRect -> CGRect? in
                let rect = OverlayGeometry.displayRect(
                    forPixelRect: pixelRect,
                    screenshotPixelSize: screenshotSize,
                    displayBounds: bounds
                ).intersection(bounds)
                return rect.width > 0 && rect.height > 0 ? rect : nil
            }
            drawAnchoredTranslations(
                layoutItems,
                canvas: bounds,
                paragraphStyle: paragraphStyle,
                obstacles: obstacleRects
            )
            return
        }

        let flows = OverlayTranslationLayout.makeFlows(
            items: layoutItems,
            canvas: bounds
        )
        guard !flows.isEmpty else { return }

        for flow in flows {
            let text = flow.text
            guard !text.isEmpty, flow.layoutRect.width > 0, flow.layoutRect.height > 0 else { continue }
            let sourceStyle = flow.items.first?.block.original.visualStyle ?? .unknown
            let targetSize = targetFontSize(for: flow.items)
            let measurement = OverlayTranslationTextFit.measure(
                text: text,
                in: flow.layoutRect,
                targetSize: targetSize,
                paragraphStyle: paragraphStyle,
                minimumSize: 0.25
            )
            let overflowKey = OverlayBackgroundCacheKey(flow.layoutRect)
            if !measurement.fits, overflowLogCache.insert(overflowKey).inserted {
                ShotLensLogger.event(
                    "overlay_text_overflow",
                    level: .warning,
                    stage: "render",
                    outcome: "degraded",
                    fields: [
                        "font_size": String(format: "%.2f", measurement.font.pointSize),
                        "required_height": String(format: "%.1f", measurement.requiredSize.height),
                        "available_height": String(format: "%.1f", flow.layoutRect.height)
                    ]
                )
            }

            let backgroundColor = sampledBackgroundColor(forPixelRect: flow.items.first?.block.original.boundingBox ?? .zero)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: measurement.font,
                .foregroundColor: resolvedTextColor(
                    sourceStyle: sourceStyle,
                    backgroundColor: backgroundColor
                ),
                .paragraphStyle: paragraphStyle
            ]
            (text as NSString).draw(
                in: flow.layoutRect,
                withAttributes: attrs
            )
        }
    }

    private func drawAnchoredTranslations(
        _ items: [OverlayTranslationLayoutItem],
        canvas: CGRect,
        paragraphStyle: NSParagraphStyle,
        obstacles: [CGRect] = []
    ) {
        let rects = OverlayTranslationLayout.anchoredRects(for: items, canvas: canvas, obstacles: obstacles)
        let ordered = items.sorted {
            if abs($0.displayRect.minY - $1.displayRect.minY) > 6 {
                return $0.displayRect.minY < $1.displayRect.minY
            }
            return $0.displayRect.minX < $1.displayRect.minX
        }
        for (item, rect) in zip(ordered, rects) {
            let normalizedSize = OverlayTranslationLayout.normalizedFontSize(for: item, among: items)
            let pixelScaleY = screenshot.map { CGFloat($0.height) / max(bounds.height, 1) } ?? max(displayScale, 1)
            let targetSize = normalizedSize > 0 ? normalizedSize / max(pixelScaleY, 1) : targetFontSize(for: [item])
            let measurement = OverlayTranslationTextFit.measure(
                text: item.block.translatedText,
                in: rect,
                targetSize: targetSize,
                paragraphStyle: paragraphStyle,
                minimumSize: 0.25
            )
            let backgroundColor = sampledBackgroundColor(forPixelRect: item.block.original.boundingBox)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: measurement.font,
                .foregroundColor: resolvedTextColor(
                    sourceStyle: item.block.original.visualStyle,
                    backgroundColor: backgroundColor
                ),
                .paragraphStyle: paragraphStyle
            ]
            (item.block.translatedText as NSString).draw(
                in: rect,
                withAttributes: attrs
            )
        }
    }

    private func targetFontSize(for items: [OverlayTranslationLayoutItem]) -> CGFloat {
        let pixelScaleY = screenshot.map { CGFloat($0.height) / max(bounds.height, 1) }
            ?? max(displayScale, 1)
        let sourceSizes = items.map { item in
            item.block.original.visualStyle.estimatedFontSize > 0
                ? item.block.original.visualStyle.estimatedFontSize / max(pixelScaleY, 1)
                : 14
        }
        return max(1, sourceSizes.reduce(0, +) / CGFloat(max(1, sourceSizes.count)))
    }

    private func restoreBackground(
        for block: TranslatedBlock,
        screenshotSize: CGSize,
        displayRect: CGRect
    ) {
        guard let screenshot else { return }
        let cacheKey = OverlayBackgroundCacheKey(block.original.boundingBox)
        let restored: CGImage?
        if let cached = restoredBackgroundCache[cacheKey] {
            restored = cached
        } else if missingBackgroundCache.contains(cacheKey) {
            restored = nil
        } else {
            restored = OverlayTextBackgroundRestorer.restoredPatch(
                from: screenshot,
                pixelRect: block.original.boundingBox,
                sourceStyle: block.original.visualStyle
            )
            if let restored {
                restoredBackgroundCache[cacheKey] = restored
            } else {
                missingBackgroundCache.insert(cacheKey)
            }
        }
        if let restored {
            let restoredPixelRect = OverlayTextBackgroundRestorer.restorationPixelRect(
                for: block.original.boundingBox,
                imageSize: screenshotSize
            )
            let restoredDisplayRect = OverlayGeometry.displayRect(
                forPixelRect: restoredPixelRect,
                screenshotPixelSize: screenshotSize,
                displayBounds: bounds
            )
            NSImage(cgImage: restored, size: restoredDisplayRect.size).draw(in: restoredDisplayRect)
        } else {
            drawFallbackBackground(in: displayRect, forPixelRect: block.original.boundingBox)
        }
    }

    private func sampledBackgroundColor(forPixelRect pixelRect: CGRect) -> NSColor {
        let cacheKey = OverlayBackgroundCacheKey(pixelRect)
        if let cached = sampledColorCache[cacheKey] {
            return cached
        }
        guard let screenshot else { return .windowBackgroundColor }
        // The OCR rectangle contains glyphs. Sampling it as background can make
        // otherwise identical labels switch between their source color and black.
        let sampleY = pixelRect.minY >= 3 ? pixelRect.minY - 3 : pixelRect.maxY
        let sample = CGRect(x: pixelRect.minX, y: sampleY, width: pixelRect.width, height: 3)
        let color = screenshot.averageColor(in: sample)
            ?? screenshot.averageColor(in: pixelRect) ?? .windowBackgroundColor
        sampledColorCache[cacheKey] = color
        return color
    }

    private func drawFallbackBackground(in displayRect: CGRect, forPixelRect pixelRect: CGRect) {
        sampledBackgroundColor(forPixelRect: pixelRect).setFill()
        NSBezierPath(rect: displayRect).fill()
    }

    private func resolvedTextColor(
        sourceStyle: TextBlockVisualStyle,
        backgroundColor: NSColor
    ) -> NSColor {
        let backgroundLuminance = backgroundColor.relativeLuminance
        if sourceStyle.foregroundLuminance >= 0 {
            let sourceColor = NSColor(
                calibratedRed: sourceStyle.foregroundRed,
                green: sourceStyle.foregroundGreen,
                blue: sourceStyle.foregroundBlue,
                alpha: 1
            )
            if sourceColor.contrastRatio(againstLuminance: backgroundLuminance) >= 2.5 {
                // OCR samples include antialiased edge pixels, so their average is
                // lighter than the original glyph on a light background.
                if backgroundLuminance > 0.65, sourceStyle.foregroundLuminance < backgroundLuminance {
                    return sourceColor.blended(withFraction: 0.18, of: .black) ?? sourceColor
                }
                return sourceColor
            }
        }
        return backgroundLuminance > 0.48 ? .black : .white
    }

    func renderToImage() -> CGImage? {
        displayIfNeeded()
        guard let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else {
            return nil
        }
        cacheDisplay(in: bounds, to: bitmap)
        return bitmap.cgImage
    }
}

private final class OverlayPinButton: NSControl {
    var onClick: (() -> Void)?
    var symbolColor: NSColor = .labelColor { didSet { needsDisplay = true } }
    var usesDarkSymbol = false { didSet { needsDisplay = true } }
    var isPinned = false {
        didSet {
            toolTip = isPinned ? "解除钉住" : "钉住浮框"
            setAccessibilityLabel(toolTip)
            needsDisplay = true
        }
    }
    private var isHovered = false { didSet { needsDisplay = true } }
    private var isPressed = false { didSet { needsDisplay = true } }

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let image = NSImage(systemSymbolName: isPinned ? "pin.fill" : "pin", accessibilityDescription: isPinned ? "解除钉住" : "钉住")
        let symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            .applying(.init(paletteColors: [isPressed || isHovered ? NSColor.controlAccentColor : symbolColor]))
        guard let configuredImage = image?.withSymbolConfiguration(symbolConfiguration) else { return }
        let imageSize = configuredImage.size
        let imageRect = CGRect(
            x: floor((bounds.width - imageSize.width) / 2),
            y: floor((bounds.height - imageSize.height) / 2),
            width: imageSize.width,
            height: imageSize.height
        )
        configuredImage.draw(
            in: imageRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1,
            respectFlipped: true,
            hints: nil
        )
    }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self else { return }
            self.isPressed = false
            self.onClick?()
        }
    }
}

enum OverlayTextBackgroundRestorer {
    static func restorationPixelRect(for pixelRect: CGRect, imageSize: CGSize) -> CGRect {
        pixelRect
            .insetBy(dx: -1, dy: -1)
            .integral
            .intersection(CGRect(origin: .zero, size: imageSize))
    }

    static func restoredPatch(
        from image: CGImage,
        pixelRect: CGRect,
        sourceStyle _: TextBlockVisualStyle
    ) -> CGImage? {
        let imageSize = CGSize(width: image.width, height: image.height)
        let targetRect = restorationPixelRect(for: pixelRect, imageSize: imageSize)
        guard !targetRect.isNull, targetRect.width >= 1, targetRect.height >= 1 else { return nil }

        let padding = max(2, min(12, Int((targetRect.height * 0.24).rounded(.up))))
        let sampleRect = targetRect
            .insetBy(dx: -CGFloat(padding), dy: -CGFloat(padding))
            .integral
            .intersection(CGRect(origin: .zero, size: imageSize))
        guard let crop = image.cropping(to: sampleRect) else { return nil }

        let sampleWidth = crop.width
        let sampleHeight = crop.height
        guard sampleWidth > 0, sampleHeight > 0,
              let samplePixels = rgbaPixels(from: crop) else { return nil }

        let targetWidth = Int(targetRect.width)
        let targetHeight = Int(targetRect.height)
        let offsetX = Int(targetRect.minX - sampleRect.minX)
        let offsetY = Int(targetRect.minY - sampleRect.minY)
        guard targetWidth > 0, targetHeight > 0,
              offsetX >= 0, offsetY >= 0,
              offsetX + targetWidth <= sampleWidth,
              offsetY + targetHeight <= sampleHeight else { return nil }

        var output = [UInt8](repeating: 0, count: targetWidth * targetHeight * 4)
        let topSampleY = max(0, offsetY - 1)
        let bottomSampleY = min(sampleHeight - 1, offsetY + targetHeight)
        let leftSampleX = max(0, offsetX - 1)
        let rightSampleX = min(sampleWidth - 1, offsetX + targetWidth)
        let cornerIndexes = [
            0,
            (sampleWidth - 1) * 4,
            ((sampleHeight - 1) * sampleWidth) * 4,
            ((sampleHeight * sampleWidth) - 1) * 4
        ]
        let ref = averageColor(at: cornerIndexes, pixels: samplePixels)
        let refR = Float(ref.red)
        let refG = Float(ref.green)
        let refB = Float(ref.blue)
        let inv255: Float = 1.0 / 255.0

        // 预先缓存每列的上下边界颜色与距离（O(W)）以及每行的左右边界颜色与距离（O(H)），
        // 避免在 W×H 内层循环重复读取边界与开方。
        struct RGBFloat {
            let r: Float
            let g: Float
            let b: Float
        }

        @inline(__always)
        func dist(_ a: RGBFloat, _ b: RGBFloat) -> Float {
            let dr = a.r - b.r
            let dg = a.g - b.g
            let db = a.b - b.b
            return (dr * dr + dg * dg + db * db).squareRoot()
        }

        var topCols = [RGBFloat]()
        var botCols = [RGBFloat]()
        var colVDist = [Float]()
        topCols.reserveCapacity(targetWidth)
        botCols.reserveCapacity(targetWidth)
        colVDist.reserveCapacity(targetWidth)

        samplePixels.withUnsafeBufferPointer { src in
            for x in 0..<targetWidth {
                let sx = offsetX + x
                let tIdx = (topSampleY * sampleWidth + sx) * 4
                let bIdx = (bottomSampleY * sampleWidth + sx) * 4
                let tc = RGBFloat(r: Float(src[tIdx]) * inv255, g: Float(src[tIdx + 1]) * inv255, b: Float(src[tIdx + 2]) * inv255)
                let bc = RGBFloat(r: Float(src[bIdx]) * inv255, g: Float(src[bIdx + 1]) * inv255, b: Float(src[bIdx + 2]) * inv255)
                topCols.append(tc)
                botCols.append(bc)
                colVDist.append(dist(tc, bc))
            }

            let hStep: Float = targetWidth == 1 ? 0.5 : 1.0 / Float(targetWidth - 1)
            let vStep: Float = targetHeight == 1 ? 0.5 : 1.0 / Float(targetHeight - 1)
            let refColor = RGBFloat(r: refR, g: refG, b: refB)

            output.withUnsafeMutableBufferPointer { dst in
                for y in 0..<targetHeight {
                    let vAmount: Float = targetHeight == 1 ? 0.5 : Float(y) * vStep
                    let vInv: Float = 1.0 - vAmount
                    let sy = offsetY + y
                    let lIdx = (sy * sampleWidth + leftSampleX) * 4
                    let rIdx = (sy * sampleWidth + rightSampleX) * 4
                    let lc = RGBFloat(r: Float(src[lIdx]) * inv255, g: Float(src[lIdx + 1]) * inv255, b: Float(src[lIdx + 2]) * inv255)
                    let rc = RGBFloat(r: Float(src[rIdx]) * inv255, g: Float(src[rIdx + 1]) * inv255, b: Float(src[rIdx + 2]) * inv255)
                    let hDist = dist(lc, rc)
                    let rowBase = y * targetWidth * 4

                    for x in 0..<targetWidth {
                        let tc = topCols[x]
                        let bc = botCols[x]
                        let vColor = RGBFloat(
                            r: tc.r * vInv + bc.r * vAmount,
                            g: tc.g * vInv + bc.g * vAmount,
                            b: tc.b * vInv + bc.b * vAmount
                        )
                        let hAmount: Float = targetWidth == 1 ? 0.5 : Float(x) * hStep
                        let hInv: Float = 1.0 - hAmount
                        let hColor = RGBFloat(
                            r: lc.r * hInv + rc.r * hAmount,
                            g: lc.g * hInv + rc.g * hAmount,
                            b: lc.b * hInv + rc.b * hAmount
                        )
                        let vScore = colVDist[x] + dist(vColor, refColor) * 0.35
                        let hScore = hDist + dist(hColor, refColor) * 0.35
                        let chosen = vScore <= hScore ? vColor : hColor
                        let outIdx = rowBase + x * 4
                        dst[outIdx] = UInt8(min(255, max(0, Int((chosen.r * 255.0).rounded()))))
                        dst[outIdx + 1] = UInt8(min(255, max(0, Int((chosen.g * 255.0).rounded()))))
                        dst[outIdx + 2] = UInt8(min(255, max(0, Int((chosen.b * 255.0).rounded()))))
                        dst[outIdx + 3] = 255
                    }
                }
            }
        }
        return makeImage(width: targetWidth, height: targetHeight, pixels: output)
    }

    private static func rgbaPixels(from image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: base,
                    width: image.width,
                    height: image.height,
                    bitsPerComponent: 8,
                    bytesPerRow: image.width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return true
        }
        return rendered ? pixels : nil
    }

    private static func makeImage(width: Int, height: Int, pixels: [UInt8]) -> CGImage? {
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    private static func interpolatedColor(
        pixels: [UInt8],
        topIndex: Int,
        bottomIndex: Int,
        amount: Double
    ) -> (red: Double, green: Double, blue: Double) {
        let inverse = 1 - amount
        return (
            red: (Double(pixels[topIndex]) * inverse + Double(pixels[bottomIndex]) * amount) / 255,
            green: (Double(pixels[topIndex + 1]) * inverse + Double(pixels[bottomIndex + 1]) * amount) / 255,
            blue: (Double(pixels[topIndex + 2]) * inverse + Double(pixels[bottomIndex + 2]) * amount) / 255
        )
    }

    private static func colorDistance(
        _ lhs: (red: Double, green: Double, blue: Double),
        _ rhs: (red: Double, green: Double, blue: Double)
    ) -> Double {
        let red = lhs.red - rhs.red
        let green = lhs.green - rhs.green
        let blue = lhs.blue - rhs.blue
        return sqrt(red * red + green * green + blue * blue)
    }

    private static func color(
        at index: Int,
        pixels: [UInt8]
    ) -> (red: Double, green: Double, blue: Double) {
        (
            red: Double(pixels[index]) / 255,
            green: Double(pixels[index + 1]) / 255,
            blue: Double(pixels[index + 2]) / 255
        )
    }

    private static func averageColor(
        at indexes: [Int],
        pixels: [UInt8]
    ) -> (red: Double, green: Double, blue: Double) {
        let colors = indexes.map { color(at: $0, pixels: pixels) }
        let count = Double(max(1, colors.count))
        return (
            red: colors.reduce(0) { $0 + $1.red } / count,
            green: colors.reduce(0) { $0 + $1.green } / count,
            blue: colors.reduce(0) { $0 + $1.blue } / count
        )
    }
}

private extension CGImage {
    func averageLuminance(in rect: CGRect) -> Double {
        let clipped = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1,
              let crop = cropping(to: clipped) else { return 0 }
        let size = 8
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bytesPerRow: size * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard rendered else { return 0 }
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let red = Double(pixels[index]) / 255
            let green = Double(pixels[index + 1]) / 255
            let blue = Double(pixels[index + 2]) / 255
            total += 0.2126 * red + 0.7152 * green + 0.0722 * blue
        }
        return total / Double(size * size)
    }

    func averageColor(in rect: CGRect) -> NSColor? {
        let clipped = rect.intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1,
              let crop = cropping(to: clipped) else { return nil }
        let size = 12
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let base = buffer.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: size,
                    height: size,
                    bitsPerComponent: 8,
                    bytesPerRow: size * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.interpolationQuality = .low
            context.draw(crop, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard rendered else { return nil }

        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var count = 0.0
        for y in 0..<size {
            for x in 0..<size where x == 0 || y == 0 || x == size - 1 || y == size - 1 {
                let index = (y * size + x) * 4
                guard pixels[index + 3] > 20 else { continue }
                red += Double(pixels[index]) / 255
                green += Double(pixels[index + 1]) / 255
                blue += Double(pixels[index + 2]) / 255
                count += 1
            }
        }
        guard count > 0 else { return nil }
        return NSColor(
            calibratedRed: red / count,
            green: green / count,
            blue: blue / count,
            alpha: 1
        )
    }
}

private extension NSColor {
    var relativeLuminance: Double {
        guard let rgb = usingColorSpace(.sRGB) else { return 1 }
        func linear(_ value: CGFloat) -> Double {
            let component = Double(value)
            return component <= 0.04045
                ? component / 12.92
                : pow((component + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(rgb.redComponent)
            + 0.7152 * linear(rgb.greenComponent)
            + 0.0722 * linear(rgb.blueComponent)
    }

    func contrastRatio(againstLuminance other: Double) -> Double {
        let lighter = max(relativeLuminance, other)
        let darker = min(relativeLuminance, other)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

fileprivate enum OverlayDisplayMode {
    case original
    case translation
}

private extension String {
    var shortStatusText: String {
        if contains("识别") { return "正在识别" }
        if contains("精译") { return "正在云端精译" }
        if contains("翻译") { return "正在翻译" }
        return self
    }
}

private extension String {
    func boundingSize(
        font: NSFont,
        width: CGFloat,
        paragraphStyle: NSParagraphStyle
    ) -> CGSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle
        ]
        return (self as NSString).boundingRect(
            with: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs
        ).size
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
