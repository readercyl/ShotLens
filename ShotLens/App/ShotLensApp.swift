import AppKit
import Carbon

/// 瞬译应用入口。双击启动后显示主窗口，同时保留菜单栏和全局快捷键。
/// onProgress 在翻译管线内部回调，用引用类型记录「已经渲染过部分译文」。
private final class PartialRenderFlag: @unchecked Sendable {
    var value = false
    var firstRenderUptime: TimeInterval?
}

private struct PreOCRContext: Sendable {
    let task: Task<[TextBlock]?, Never>
    let displayPixelRect: CGRect
    let expandedPixelRect: CGRect
}

/// 仅在预 OCR 未命中或手动重新识别时按需裁剪外围上下文图像，
/// 让 100% 命中 `preocr_hit` 的常规松手路径跳过整张扩展区域位图重绘。
private final class LazyOCRCaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private let frozenSnapshot: FrozenScreenshot
    private let captureSelection: CGRect
    private let userSelection: CGRect
    let displayUserSelectionOrigin: CGPoint
    private var cached: CapturedScreenshot?

    init(
        frozenSnapshot: FrozenScreenshot,
        captureSelection: CGRect,
        userSelection: CGRect,
        displayUserSelectionOrigin: CGPoint
    ) {
        self.frozenSnapshot = frozenSnapshot
        self.captureSelection = captureSelection
        self.userSelection = userSelection
        self.displayUserSelectionOrigin = displayUserSelectionOrigin
    }

    func resolve() throws -> CapturedScreenshot? {
        if let existing = lock.withLock({ cached }) {
            return existing
        }
        let cropped = try ScreenshotCapture().crop(
            frozenSnapshot: frozenSnapshot,
            selection: captureSelection,
            userSelection: userSelection,
            writesPNG: false,
            normalizesImage: false
        )
        lock.withLock { cached = cropped }
        return cropped
    }
}

/// 拖拽框选期纯本地端侧预翻译协调器：
/// 利用冻屏后 preOCR 完成（~55ms）到用户松手（平均 2–5s）之间的空闲窗口，
/// 按“实时拖拽选区优先 → 光标邻近语义块次之”的顺序在 Apple ANE 上逐块微批预翻译并写入纯内存 LRU 缓存。
/// 松手或取消时同步置停，绝不阻塞主流程、绝不上传云端、绝不落盘。
private final class DragPreTranslationCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var latestSelectionRect: CGRect?
    private var selectionRevision = 0
    private var workerTask: Task<Void, Never>?
    private var pretranslatedCount = 0

    private let frozenSnapshot: FrozenScreenshot
    private let initialMousePixelPoint: CGPoint
    private let preOCRTask: Task<[TextBlock]?, Never>
    private let maxBlocksPerCapture = 14
    private let maxCharactersPerCapture = 3_500

    init(
        frozenSnapshot: FrozenScreenshot,
        initialMouseLocation: CGPoint,
        preOCRTask: Task<[TextBlock]?, Never>
    ) {
        self.frozenSnapshot = frozenSnapshot
        let scaleX = CGFloat(frozenSnapshot.image.width) / max(frozenSnapshot.screenRect.width, 1)
        let scaleY = CGFloat(frozenSnapshot.image.height) / max(frozenSnapshot.screenRect.height, 1)
        self.initialMousePixelPoint = CGPoint(
            x: (initialMouseLocation.x - frozenSnapshot.screenRect.minX) * scaleX,
            y: (frozenSnapshot.screenRect.maxY - initialMouseLocation.y) * scaleY
        )
        self.preOCRTask = preOCRTask
    }

    func start() {
        guard AppleTranslationEngine.isOfflineAccelerationEnabled,
              AppleTranslationEngine.isPlatformSupported,
              AppleTranslationEngine.shared.hasAnyInstalledPackCached else { return }
        if #available(macOS 26.0, *) {
            lock.withLock {
                guard !stopped, workerTask == nil else { return }
                workerTask = Task.detached(priority: .utility) { [weak self] in
                    await self?.run()
                }
            }
        }
    }

    func updateSelection(_ screenRect: CGRect) {
        lock.withLock {
            guard !stopped else { return }
            latestSelectionRect = screenRect
            selectionRevision += 1
        }
    }

    @discardableResult
    func stop() -> Int {
        let (task, count): (Task<Void, Never>?, Int) = lock.withLock {
            stopped = true
            let t = workerTask
            workerTask = nil
            return (t, pretranslatedCount)
        }
        task?.cancel()
        return count
    }

    private func isActive() -> Bool {
        lock.withLock { !stopped }
    }

    private func currentSelectionSnapshot() -> (rect: CGRect?, revision: Int) {
        lock.withLock { (latestSelectionRect, selectionRevision) }
    }

    private func addPretranslated(_ delta: Int) {
        guard delta > 0 else { return }
        lock.withLock { pretranslatedCount += delta }
    }

    private func run() async {
        guard let fullBlocks = await preOCRTask.value, !fullBlocks.isEmpty else { return }
        guard isActive(), !Task.isCancelled else { return }

        let screenGroups = SemanticTextGrouper.merge(fullBlocks)
        guard !screenGroups.isEmpty else { return }

        let cursorPoint = initialMousePixelPoint
        let proximityTexts: [String] = {
            let sorted = screenGroups.sorted { lhs, rhs in
                Self.squaredDistance(from: cursorPoint, to: lhs.boundingBox)
                    < Self.squaredDistance(from: cursorPoint, to: rhs.boundingBox)
            }
            var result: [String] = []
            var totalChars = 0
            for group in sorted {
                let text = group.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if result.count >= maxBlocksPerCapture || totalChars + text.count > maxCharactersPerCapture {
                    break
                }
                result.append(text)
                totalChars += text.count
            }
            return result
        }()

        var lastHandledRevision = -1
        var proximityDone = false

        while isActive() && !Task.isCancelled {
            let selection = currentSelectionSnapshot()

            // 优先 1：用户正在拖拽选框时，直接按与松手后一致的切片+分组逻辑预翻译框内语义块。
            if let _ = selection.rect, selection.revision != lastHandledRevision {
                try? await Task.sleep(nanoseconds: 70_000_000)
                guard isActive(), !Task.isCancelled else { break }
                let fresh = currentSelectionSnapshot()
                let handledRev = fresh.revision
                lastHandledRevision = handledRev
                if let dragRect = fresh.rect,
                   let pixelRect = SelectionGeometry.cropPixelRect(for: dragRect, in: frozenSnapshot) {
                    let selected = SelectionGeometry.selectedBlocks(from: fullBlocks, in: pixelRect)
                    let dragGroups = SemanticTextGrouper.merge(selected)
                    var dragTexts: [String] = []
                    var totalChars = 0
                    for group in dragGroups {
                        let text = group.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !text.isEmpty else { continue }
                        if dragTexts.count >= maxBlocksPerCapture || totalChars + text.count > maxCharactersPerCapture {
                            break
                        }
                        dragTexts.append(text)
                        totalChars += text.count
                    }
                    if !dragTexts.isEmpty {
                        let count = await AppleTranslationEngine.shared.pretranslateSpeculatively(
                            dragTexts,
                            shouldContinue: { [weak self] in
                                guard let self else { return false }
                                return self.isActive() && self.currentSelectionSnapshot().revision == handledRev
                            }
                        )
                        addPretranslated(count)
                    }
                    continue
                }
            }

            // 优先 2：尚未开始拖框或框内已预翻完时，按光标邻近度成批预翻译（保留完整文档级语种先验）。
            if !proximityDone && !proximityTexts.isEmpty {
                let revAtStart = selection.revision
                let count = await AppleTranslationEngine.shared.pretranslateSpeculatively(
                    proximityTexts,
                    shouldContinue: { [weak self] in
                        guard let self else { return false }
                        return self.isActive() && self.currentSelectionSnapshot().revision == revAtStart
                    }
                )
                addPretranslated(count)
                if currentSelectionSnapshot().revision == revAtStart {
                    proximityDone = true
                }
                continue
            }

            // 等待后续拖拽更新或松手停止信号。
            try? await Task.sleep(nanoseconds: 90_000_000)
        }
    }

    private static func squaredDistance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return dx * dx + dy * dy
    }
}

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static var retainedDelegate: AppDelegate?
    nonisolated static let showsInDockKey = "ShotLens_ShowsInDock"
    nonisolated static let showsInMenuBarKey = "ShotLens_ShowsInMenuBar"

    /// 菜单栏图标偏好；默认显示。
    nonisolated static var showsInMenuBar: Bool {
        UserDefaults.standard.object(forKey: showsInMenuBarKey) as? Bool ?? true
    }

    private static let legacyDefaultsSuiteName = "com.qingcheng.shotlens"
    private static let legacyDefaultsMigrationKey = "ShotLens_DidMigrateLegacyDefaults"
    private static let releaseDefaultsSuiteName = "com.qingcheng.shotlens.mac"
    private static let devReleaseDefaultsSeededKey = "ShotLens_DevDidSeedFromRelease"

    private var statusItem: NSStatusItem?
    private var hotKeyRef: EventHotKeyRef?
    private var hotKeyHandlerRef: EventHandlerRef?
    private var hotKeyID = EventHotKeyID(signature: 0x53484F54, id: 1) // "SHOT"
    private let mainWindowController = MainWindowController()
    private var resultOverlay: OverlayWindow?
    private var activeSelectionOverlay: InProcessSelectionOverlay?
    private var isProcessing = false
    private var activeFlowTask: Task<Void, Never>?
    private var activeTranslationTask: Task<Void, Never>?
    private var translationAttemptGate = PipelineAttemptGate()
    private var translationAttemptNumber = 0
    private var activeRun: ShotLensRunContext?
    private var isRecordingShortcut = false
    /// 弱引用 self 供 C 回调使用
    nonisolated(unsafe) static var shared: AppDelegate?

    static func main() {
        migrateLegacyDefaultsIfNeeded()
        seedDevelopmentDefaultsFromReleaseIfNeeded()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        retainedDelegate = delegate
        app.delegate = delegate
        app.run()
    }

    private static func migrateLegacyDefaultsIfNeeded() {
        guard Bundle.main.bundleIdentifier != "com.qingcheng.shotlens.mac.development" else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: legacyDefaultsMigrationKey),
              let legacyDefaults = UserDefaults(suiteName: legacyDefaultsSuiteName) else { return }

        for (key, value) in legacyDefaults.dictionaryRepresentation()
            where key.hasPrefix("ShotLens_") && defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
        defaults.set(true, forKey: legacyDefaultsMigrationKey)
    }

    /// 开发版首次启动时只读复制正式版的 API 地址、模型与快捷键到开发版独立配置，
    /// 绝不写回或修改正式版任何配置，也不改变开发版独立的 Dock/菜单栏/开机启动策略。
    private static func seedDevelopmentDefaultsFromReleaseIfNeeded() {
        guard Bundle.main.bundleIdentifier == "com.qingcheng.shotlens.mac.development" else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: devReleaseDefaultsSeededKey),
              let releaseDefaults = UserDefaults(suiteName: releaseDefaultsSuiteName) else { return }

        let keysToInherit = [
            TranslationSettings.apiEndpointKey,
            TranslationSettings.modelKey,
            "ShotLens_GlobalHotKey"
        ]
        var copiedAny = false
        for key in keysToInherit {
            let existingString = (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if defaults.object(forKey: key) == nil || (key != "ShotLens_GlobalHotKey" && existingString.isEmpty),
               let releaseValue = releaseDefaults.object(forKey: key) {
                defaults.set(releaseValue, forKey: key)
                copiedAny = true
            }
        }
        if copiedAny {
            defaults.set(true, forKey: devReleaseDefaultsSeededKey)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        ProcessInfo.processInfo.disableAutomaticTermination("ShotLens stays active for menu bar capture")
        let showsInDock = UserDefaults.standard.object(forKey: Self.showsInDockKey) as? Bool ?? true
        NSApp.setActivationPolicy(showsInDock ? .regular : .accessory)
        setupMainMenu()
        setupMenuBar()
        installHotKeyHandler()
        registerGlobalHotKey()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotKeyDidChange),
            name: ShortcutRecorder.hotKeyChangedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotKeyRecordingDidBegin),
            name: ShortcutRecorder.recordingDidBeginNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(hotKeyRecordingDidEnd),
            name: ShortcutRecorder.recordingDidEndNotification,
            object: nil
        )

        openMainWindow()
        DispatchQueue.main.async {
            AppDelegate.signalUpdateReady()
        }
        // 立即刷新 Apple 离线语言包状态（避免冷启立刻按热键时未查完），并稍后预热常驻 OCR 守护进程。
        AppleTranslationEngine.shared.refreshAvailabilityAndPrewarm()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            OCREngine.prewarmDaemon()
            ScreenshotCapture.prewarmDisplayCacheIfAuthorized()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        OCREngine.shutdownDaemon()
    }

    private static func signalUpdateReady() {
        let arguments = CommandLine.arguments
        guard arguments.count == 3, arguments[1] == "--shotlens-update-ready" else { return }
        let marker = URL(fileURLWithPath: arguments[2])
        let directory = marker.deletingLastPathComponent()
        let tempDirectory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        guard marker.lastPathComponent == "ready",
              directory.lastPathComponent.hasPrefix("shotlens-ready."),
              directory.deletingLastPathComponent().resolvingSymlinksInPath().path == tempDirectory else { return }
        let pid = String(ProcessInfo.processInfo.processIdentifier)
        do {
            try pid.write(to: marker, atomically: true, encoding: .utf8)
        } catch {
            ShotLensLogger.event("update_ready_signal_failed", level: .error, stage: "update", outcome: "failed", error: error)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openMainWindow()
        return true
    }

    @objc private func hotKeyDidChange() {
        guard !isRecordingShortcut else { return }
        unregisterGlobalHotKey()
        registerGlobalHotKey()
    }

    @objc private func hotKeyRecordingDidBegin() {
        isRecordingShortcut = true
        unregisterGlobalHotKey()
    }

    @objc private func hotKeyRecordingDidEnd() {
        isRecordingShortcut = false
        unregisterGlobalHotKey()
        registerGlobalHotKey()
    }

    func openPreferences() {
        openMainWindow()
    }

    func openMainWindow() {
        mainWindowController.show(
            onStartCapture: { [weak self] in
                self?.startCapture()
            },
            onOpenPermissions: { [weak self] in
                self?.openScreenCapturePrivacySettings()
            }
        )
    }

    func startCapture() {
        handleHotKey()
    }

    // MARK: - 主菜单

    private func setupMainMenu() {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? "ShotLens"
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        // ── 应用菜单 ──
        let appMenu = NSMenu()
        let appMenuItem = mainMenu.addItem(withTitle: appName, action: nil, keyEquivalent: "")
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "关于 \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "设置…", action: #selector(openPreferencesMenuItem), keyEquivalent: ",")
        appMenu.addItem(.separator())
        let servicesItem = appMenu.addItem(withTitle: "服务", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "服务")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "隐藏 \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let hideOthersItem = appMenu.addItem(withTitle: "隐藏其他", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "显示全部", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // ── 编辑菜单（Cmd+V/Cmd+C/Cmd+X 依赖这个）──
        let editMenu = NSMenu(title: "编辑")
        let editMenuItem = mainMenu.addItem(withTitle: "编辑", action: nil, keyEquivalent: "")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        // ── 窗口菜单 ──
        let windowMenuItem = mainMenu.addItem(withTitle: "窗口", action: nil, keyEquivalent: "")
        let windowMenu = NSMenu(title: "窗口")
        windowMenuItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windowMenu
    }

    // MARK: - 菜单栏

    /// 菜单栏图标与 Dock 图标各自独立，可只留其中一个。
    nonisolated func setMenuBarVisibility(_ visible: Bool) {
        UserDefaults.standard.set(visible, forKey: Self.showsInMenuBarKey)
        MainActor.assumeIsolated { statusItem?.isVisible = visible }
    }

    private func setupMenuBar() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.isVisible = Self.showsInMenuBar

        if let button = item.button {
            button.image = makeMenuBarTemplateIcon()
            button.title = ""
            button.imagePosition = .imageOnly
            button.toolTip = "瞬译"
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(
            title: "显示主窗口",
            action: #selector(showMainWindowMenuItem),
            keyEquivalent: ""
        ))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: "开始截图",
            action: #selector(startCaptureFromMenu),
            keyEquivalent: ""
        ))
        menu.addItem(NSMenuItem(
            title: "打开屏幕录制权限",
            action: #selector(openPermissionsMenuItem),
            keyEquivalent: ""
        ))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: "设置",
            action: #selector(openPreferencesMenuItem),
            keyEquivalent: ","
        ))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(
            title: "退出应用",
            action: #selector(quitApp),
            keyEquivalent: "q"
        ))
        item.menu = menu
        statusItem = item
    }

    private func makeMenuBarTemplateIcon() -> NSImage {
        let size = NSSize(width: 18, height: 18)
        if let image = NSImage(named: "ShotLensMenuBarTemplate") {
            image.size = size
            image.isTemplate = true
            image.accessibilityDescription = "ShotLens"
            return image
        }

        let image = NSImage(size: size)
        image.lockFocus()

        let text = "译" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14.5, weight: .black),
            .foregroundColor: NSColor.black
        ]
        let textSize = text.size(withAttributes: attributes)
        text.draw(
            in: NSRect(
                x: (size.width - textSize.width) / 2,
                y: (size.height - textSize.height) / 2 + 0.5,
                width: textSize.width,
                height: textSize.height
            ),
            withAttributes: attributes
        )

        image.unlockFocus()
        image.isTemplate = true
        image.accessibilityDescription = "ShotLens"
        return image
    }

    @objc private func openPreferencesMenuItem() {
        openPreferences()
    }

    @objc private func openPermissionsMenuItem() {
        openScreenCapturePrivacySettings()
    }

    @objc private func showMainWindowMenuItem() {
        openMainWindow()
    }

    @objc private func startCaptureFromMenu() {
        startCapture()
    }

    @objc private func quitApp() {
        OCREngine.shutdownDaemon()
        unregisterGlobalHotKey()
        uninstallHotKeyHandler()
        NSApp.terminate(nil)
    }

    // MARK: - 全局快捷键

    private func installHotKeyHandler() {
        guard hotKeyHandlerRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: OSType(kEventHotKeyPressed)
        )

        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            { (_, event, _) -> OSStatus in
                var eventHotKeyID = EventHotKeyID()
                GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &eventHotKeyID
                )

                guard eventHotKeyID.signature == 0x53484F54 else {
                    return noErr
                }

                Task { @MainActor in
                    AppDelegate.shared?.handleHotKey()
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &hotKeyHandlerRef
        )

        if status != noErr {
            ShotLensLogger.event(
                "hotkey_handler_install_failed",
                level: .error,
                stage: "hotkey",
                outcome: "failed",
                fields: ["error_number": String(status)]
            )
        }
    }

    private func registerGlobalHotKey() {
        guard hotKeyRef == nil else { return }
        guard hotKeyHandlerRef != nil else {
            ShotLensLogger.event(
                "hotkey_registration_blocked",
                level: .error,
                stage: "hotkey",
                outcome: "failed",
                fields: ["error_code": "hotkey.handler_missing"]
            )
            return
        }

        let hotKey = HotKey.loadSavedOrDefault()
        ShotLensLogger.event("hotkey_registration_started", stage: "hotkey")

        let status = RegisterEventHotKey(
            UInt32(hotKey.keyCode),
            UInt32(hotKey.modifiers),
            hotKeyID,
            GetEventDispatcherTarget(),
            0,
            &hotKeyRef
        )

        if status != noErr {
            ShotLensLogger.event(
                "hotkey_registration_failed",
                level: .error,
                stage: "hotkey",
                outcome: "failed",
                fields: ["error_number": String(status)]
            )
            // 新组合注册失败时回滚默认组合，避免全局热键整体失效且用户无从发现。
            let fallback = HotKey.default
            if fallback.keyCode != hotKey.keyCode || fallback.modifiers != hotKey.modifiers {
                var fallbackRef: EventHotKeyRef?
                if RegisterEventHotKey(
                    UInt32(fallback.keyCode),
                    UInt32(fallback.modifiers),
                    hotKeyID,
                    GetEventDispatcherTarget(),
                    0,
                    &fallbackRef
                ) == noErr {
                    hotKeyRef = fallbackRef
                    _ = fallback.save()
                    NotificationCenter.default.post(
                        name: ShortcutRecorder.hotKeyChangedNotification,
                        object: fallback
                    )
                }
            }
            return
        }

        ShotLensLogger.event("hotkey_registration_completed", stage: "hotkey", outcome: "success")
    }

    private func unregisterGlobalHotKey() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
            ShotLensLogger.event("hotkey_unregistered", stage: "hotkey", outcome: "success")
        }
    }

    private func uninstallHotKeyHandler() {
        if let ref = hotKeyHandlerRef {
            RemoveEventHandler(ref)
            hotKeyHandlerRef = nil
        }
    }

    // MARK: - 主流程

    private func handleHotKey(trigger: String = "hotkey") {
        // 浮层还开着（含钉住状态）时，热键先关闭它，让上一次流程正常收尾。
        if let overlay = resultOverlay {
            overlay.requestDismiss()
            return
        }
        guard !isProcessing else {
            ShotLensLogger.event("capture_trigger_ignored", level: .warning, stage: "flow", outcome: "busy", fields: ["trigger": trigger])
            return
        }
        isProcessing = true
        translationAttemptNumber = 0
        let run = ShotLensLogger.startRun(trigger: trigger)
        activeRun = run

        // 确保最新设置已写入 UserDefaults，翻译链路才能读到
        mainWindowController.flushPendingSave()

        activeFlowTask = Task { [weak self] in
            guard let self else { return }
            let shouldReselect = await ShotLensLogger.withRun(run) {
                await self.executeTranslationFlow(run: run)
            }
            guard self.activeRun?.id == run.id else { return }
            self.activeFlowTask = nil
            self.activeRun = nil
            self.isProcessing = false
            ShotLensLogger.event(
                "run_finished",
                run: run,
                stage: "flow",
                outcome: shouldReselect ? "reselect" : "finished",
                fields: ["total_duration_ms": String(run.elapsedMilliseconds())]
            )
            if shouldReselect {
                self.handleHotKey(trigger: "reselect")
            }
        }
    }

    private func executeTranslationFlow(run: ShotLensRunContext) async -> Bool {
        // 从文本框直接抓设置，不依赖 UserDefaults 时序
        let translationSettings = mainWindowController.currentDraftSettings()

        var hasOfflineEngine = AppleTranslationEngine.isOfflineAccelerationEnabled
            && AppleTranslationEngine.shared.hasAnyInstalledPackCached
        if !hasOfflineEngine,
           AppleTranslationEngine.isOfflineAccelerationEnabled,
           AppleTranslationEngine.isPlatformSupported,
           !AppleTranslationEngine.shared.hasCheckedAvailabilityCached {
            hasOfflineEngine = await AppleTranslationEngine.shared.ensureAvailabilityChecked()
        }
        guard translationSettings.isLLMConfigured || hasOfflineEngine else {
            let failure = PipelineFailurePresentation.make(kind: .apiNotConfigured)
            ShotLensLogger.event("configuration_missing", level: .warning, stage: "preflight", outcome: "failed", fields: ["recovery": "open_settings"])
            openMainWindow()
            mainWindowController.showPipelineFailure(failure)
            return false
        }

        let capture = ScreenshotCapture()
        let targetMouseLocation = NSEvent.mouseLocation

        guard capture.hasScreenCaptureAccess() else {
            ShotLensLogger.event("screen_permission_missing", level: .warning, stage: "preflight", outcome: "failed")
            openMainWindow()
            mainWindowController.showPipelineMessage("无法截取屏幕", detail: "请先开启屏幕录制权限。")
            return false
        }

        mainWindowController.hide()

        let frozenSnapshot: FrozenScreenshot
        let captureStartedAt = ProcessInfo.processInfo.systemUptime
        ShotLensLogger.event("capture_started", stage: "capture")
        do {
            guard let snapshot = try await capture.captureFrozenDisplay(containing: targetMouseLocation) else {
                presentPreOverlayFailure(.captureFailed, event: "capture_empty", error: nil)
                return false
            }
            frozenSnapshot = snapshot
        } catch {
            presentPreOverlayFailure(.captureFailed, event: "capture_failed", error: error)
            return false
        }
        ShotLensLogger.event(
            "capture_completed",
            stage: "capture",
            outcome: "success",
            fields: [
                "duration_ms": String(Int((ProcessInfo.processInfo.systemUptime - captureStartedAt) * 1_000)),
                "image_width": String(frozenSnapshot.image.width),
                "image_height": String(frozenSnapshot.image.height)
            ]
        )

        // 冻屏就绪瞬间：利用用户拖动框选（平均 ~2.4s）的空闲窗口，
        // 1) 在常驻 OCR 守护进程中纯本地预识别全屏文字（M4 约 50ms，绝不落盘、绝不上传）；
        // 2) 若 Apple 离线包可用，接力按选区/光标邻近度在端侧 ANE 投机预翻译至纯内存缓存（零网络、零费用）；
        // 3) 仅在离线不可用且已配置云端 API 时预热 TCP/TLS 连接池。
        let frozenImageForPreOCR = frozenSnapshot.image
        let preOCRTask = Task<[TextBlock]?, Never>(priority: .userInitiated) {
            try? await OCREngine().recognizeFastDirect(image: frozenImageForPreOCR)
        }
        let dragPreTranslator = DragPreTranslationCoordinator(
            frozenSnapshot: frozenSnapshot,
            initialMouseLocation: targetMouseLocation,
            preOCRTask: preOCRTask
        )
        dragPreTranslator.start()
        var preOCRTransferred = false
        defer {
            _ = dragPreTranslator.stop()
            if !preOCRTransferred {
                preOCRTask.cancel()
            }
        }
        if !hasOfflineEngine && translationSettings.isLLMConfigured {
            LLMConnectionPrewarmer.prewarm(settings: translationSettings)
        }

        let selection: CGRect?
        let selectionStartedAt = ProcessInfo.processInfo.systemUptime
        ShotLensLogger.event("selection_started", stage: "selection")
        let selectionOverlay = InProcessSelectionOverlay()
        activeSelectionOverlay = selectionOverlay
        selection = await selectionOverlay.select(
            frozenScreenshot: frozenSnapshot,
            onSelectionChanged: { rect in
                dragPreTranslator.updateSelection(rect)
            }
        )
        activeSelectionOverlay = nil
        let pretranslatedCount = dragPreTranslator.stop()

        guard let selection else {
            preOCRTask.cancel()
            ShotLensLogger.event("selection_cancelled", stage: "selection", outcome: "cancelled")
            return false
        }
        let translationStartedUptime = ProcessInfo.processInfo.systemUptime
        ShotLensLogger.event(
            "selection_completed",
            stage: "selection",
            outcome: "success",
            fields: [
                "duration_ms": String(Int((ProcessInfo.processInfo.systemUptime - selectionStartedAt) * 1_000)),
                "selection_width": String(Int(selection.width.rounded())),
                "selection_height": String(Int(selection.height.rounded())),
                "pretranslate_count": String(pretranslatedCount)
            ]
        )

        let cropStartedAt = ProcessInfo.processInfo.systemUptime
        let captureSelection = SelectionGeometry.expandedRect(
            for: selection,
            within: frozenSnapshot.screenRect
        )
        // 零拷贝裁剪显示图（跳过同步 CPU 全图重绘），外围 OCR 裁剪延迟到 preOCR 未命中时才按需执行。
        let displayCapture: CapturedScreenshot?
        do {
            displayCapture = try capture.crop(
                frozenSnapshot: frozenSnapshot,
                selection: selection,
                writesPNG: false,
                normalizesImage: false
            )
        } catch {
            displayCapture = nil
            ShotLensLogger.event("display_crop_failed", level: .error, stage: "crop", outcome: "failed", error: error)
        }
        guard let displayCapture else {
            presentPreOverlayFailure(.cropFailed, event: "display_crop_empty", error: nil)
            return false
        }
        let cropDurationMs = max(0, Int((ProcessInfo.processInfo.systemUptime - cropStartedAt) * 1_000))
        // 异步编码并写入剪贴板，避免阻塞浮框展示和翻译启动。
        Task(priority: .utility) {
            let clipboardStartedAt = ProcessInfo.processInfo.systemUptime
            await ClipboardManager().copyImageToClipboard(image: displayCapture.image)
            ShotLensLogger.event(
                "selection_copied",
                run: run,
                stage: "crop",
                outcome: "success",
                fields: [
                    "crop_ms": String(cropDurationMs),
                    "clipboard_ms": String(max(0, Int((ProcessInfo.processInfo.systemUptime - clipboardStartedAt) * 1_000)))
                ]
            )
        }

        let displayScale = SelectionGeometry.displayScale(
            forPixelSize: CGSize(width: displayCapture.image.width, height: displayCapture.image.height),
            captureRect: selection
        )

        let ocrCaptureProvider = LazyOCRCaptureBox(
            frozenSnapshot: frozenSnapshot,
            captureSelection: captureSelection,
            userSelection: selection,
            displayUserSelectionOrigin: displayCapture.userSelectionRectInImage.origin
        )

        let preOCRContext: PreOCRContext?
        if let displayPixelRect = SelectionGeometry.cropPixelRect(for: selection, in: frozenSnapshot),
           let expandedPixelRect = SelectionGeometry.cropPixelRect(for: captureSelection, in: frozenSnapshot) {
            preOCRTransferred = true
            preOCRContext = PreOCRContext(
                task: preOCRTask,
                displayPixelRect: displayPixelRect,
                expandedPixelRect: expandedPixelRect
            )
        } else {
            preOCRTask.cancel()
            preOCRContext = nil
        }

        return await showInteractiveOverlay(
            ocrCaptureProvider: ocrCaptureProvider,
            displayImage: displayCapture.image,
            selection: displayCapture.screenRect,
            displayScale: displayScale,
            translationSettings: translationSettings,
            run: run,
            translationStartedUptime: translationStartedUptime,
            preOCRContext: preOCRContext
        )
    }

    private func presentPreOverlayFailure(
        _ kind: PipelineFailureKind,
        event: String,
        error: Error?
    ) {
        ShotLensLogger.event(event, level: .error, stage: "capture", outcome: "failed", error: error)
        let failure = PipelineFailurePresentation.make(kind: kind)
        openMainWindow()
        mainWindowController.showPipelineFailure(failure)
    }

    private func openScreenCapturePrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func translate(
        ocrCaptureProvider: LazyOCRCaptureBox,
        displayPixelSize: CGSize,
        overlay: OverlayWindow?,
        settings: TranslationSettings,
        run: ShotLensRunContext,
        attemptID: UUID,
        onReselect: @escaping @MainActor () -> Void,
        preOCRContext: PreOCRContext? = nil
    ) async {
        overlay?.setProcessing("正在识别文字...")

        let ocr = OCREngine()
        let ocrStartedAt = ProcessInfo.processInfo.systemUptime
        ShotLensLogger.event("ocr_started", stage: "ocr", fields: ["attempt": String(translationAttemptNumber)])

        var textBlocks: [TextBlock] = []
        var selectedTextBlocks: [TextBlock] = []
        var selectionRectForContext = CGRect.zero
        var cropRectForDisplay = CGRect.zero
        var ocrMode = "daemon_fast"

        if let preOCRContext {
            if let fullBlocks = await preOCRContext.task.value, !fullBlocks.isEmpty {
                if Task.isCancelled {
                    finishTranslationAttempt(attemptID)
                    return
                }
                // 隐私与范围边界：
                // 1) 上下文候选 `scoped` 严格裁剪到 `expandedPixelRect` 内，绝不把整屏其余文字带入 CONTEXT ONLY；
                // 2) 选中块 `candidateSelected` 直接基于 `fullBlocks` 切片，保留完整 `selectableRuns` 避免宽行被二次切片丢弃。
                let scoped = SelectionGeometry.selectedBlocks(
                    from: fullBlocks,
                    in: preOCRContext.expandedPixelRect
                )
                let candidateSelected = SelectionGeometry.selectedBlocks(
                    from: fullBlocks,
                    in: preOCRContext.displayPixelRect
                )
                if !candidateSelected.isEmpty && OCREngine.shouldAcceptFastResult(candidateSelected) {
                    textBlocks = scoped
                    selectedTextBlocks = candidateSelected
                    selectionRectForContext = preOCRContext.displayPixelRect
                    cropRectForDisplay = preOCRContext.displayPixelRect
                    ocrMode = "preocr_hit"
                }
            } else if Task.isCancelled {
                finishTranslationAttempt(attemptID)
                return
            }
        }

        if selectedTextBlocks.isEmpty {
            let captured: CapturedScreenshot
            do {
                guard let resolved = try ocrCaptureProvider.resolve() else {
                    finishTranslationAttempt(attemptID)
                    ShotLensLogger.event("ocr_crop_empty", level: .error, stage: "crop", outcome: "failed")
                    overlay?.onRetry = onReselect
                    overlay?.setFailure(PipelineFailurePresentation.make(kind: .cropFailed))
                    return
                }
                captured = resolved
            } catch {
                finishTranslationAttempt(attemptID)
                ShotLensLogger.event("ocr_crop_failed", level: .error, stage: "crop", outcome: "failed", error: error)
                overlay?.onRetry = onReselect
                overlay?.setFailure(PipelineFailurePresentation.make(kind: .cropFailed))
                return
            }
            selectionRectForContext = captured.userSelectionRectInImage
            cropRectForDisplay = CGRect(
                x: captured.userSelectionRectInImage.minX - ocrCaptureProvider.displayUserSelectionOrigin.x,
                y: captured.userSelectionRectInImage.minY - ocrCaptureProvider.displayUserSelectionOrigin.y,
                width: displayPixelSize.width,
                height: displayPixelSize.height
            )
            do {
                let recognition = try await ocr.recognizeResult(image: captured.image)
                textBlocks = recognition.blocks
                ocrMode = recognition.mode
                try Task.checkCancellation()
            } catch {
                finishTranslationAttempt(attemptID)
                if error is CancellationError { return }
                let kind = (error as? OCREngineError)?.failureKind ?? .ocrFailed
                ShotLensLogger.event("ocr_failed", level: .error, stage: "ocr", outcome: "failed", error: error)
                overlay?.setFailure(PipelineFailurePresentation.make(kind: kind))
                return
            }
            selectedTextBlocks = SelectionGeometry.selectedBlocks(from: textBlocks, in: captured.userSelectionRectInImage)
        }

        guard !selectedTextBlocks.isEmpty else {
            finishTranslationAttempt(attemptID)
            ShotLensLogger.event("ocr_empty", level: .warning, stage: "ocr", outcome: "empty", fields: ["ocr_mode": ocrMode])
            overlay?.onRetry = onReselect
            overlay?.setFailure(PipelineFailurePresentation.make(kind: .noText))
            return
        }
        let displayTextBlocks = selectedTextBlocks.compactMap {
            SelectionGeometry.mapOCRBlockToDisplay(
                $0,
                userSelectionRectInOCR: cropRectForDisplay,
                displayPixelSize: displayPixelSize
            )
        }
        ShotLensLogger.event(
            "ocr_completed",
            stage: "ocr",
            outcome: "success",
            fields: [
                "duration_ms": String(Int((ProcessInfo.processInfo.systemUptime - ocrStartedAt) * 1_000)),
                "ocr_mode": ocrMode,
                "ocr_block_count": String(textBlocks.count),
                "selected_block_count": String(selectedTextBlocks.count),
                "display_block_count": String(displayTextBlocks.count)
            ]
        )
        let semanticBlocks = SemanticTextGrouper.merge(displayTextBlocks)
        let contentPlan = TranslationContentPlan.make(from: semanticBlocks)
        guard !contentPlan.sourceTexts.isEmpty else {
            finishTranslationAttempt(attemptID)
            ShotLensLogger.event("translation_content_empty", level: .warning, stage: "planning", outcome: "empty")
            overlay?.onRetry = onReselect
            overlay?.setFailure(PipelineFailurePresentation.make(kind: .noForeignText))
            return
        }
        // 在翻译等待间隙提前后台计算各文本块的原位背景修复补丁。
        overlay?.prewarmBackgroundPatches(for: semanticBlocks)

        let contextTexts: [String]
        if contentPlan.shouldUseNearbyContext {
            let contextCandidates = textBlocks.filter {
                SelectionGeometry.isOutside($0.boundingBox, selection: selectionRectForContext)
            }
            contextTexts = TranslationContextBuilder.make(
                from: contextCandidates,
                excluding: contentPlan.sourceTexts
            )
        } else {
            contextTexts = []
        }
        let scenario = TranslationScenario.classify(sourceTexts: contentPlan.sourceTexts)
        ShotLensLogger.event(
            "translation_plan_completed",
            stage: "planning",
            outcome: "success",
            fields: [
                "scenario": scenario.rawValue,
                "semantic_block_count": String(semanticBlocks.count),
                "context_count": String(contextTexts.count),
                "total_count": String(contentPlan.sourceTexts.count),
                "character_count": String(contentPlan.sourceTexts.reduce(0) { $0 + $1.count })
            ]
        )

        configureTranslationRetry(
            contentPlan: contentPlan,
            contextTexts: contextTexts,
            overlay: overlay,
            settings: settings,
            run: run,
            existingTranslations: nil
        )
        await translateRecognized(
            contentPlan,
            contextTexts: contextTexts,
            overlay: overlay,
            settings: settings,
            run: run,
            attemptID: attemptID,
            existingTranslations: nil,
            preferCloudOnly: false
        )
    }

    private func configureTranslationRetry(
        contentPlan: TranslationContentPlan,
        contextTexts: [String],
        overlay: OverlayWindow?,
        settings: TranslationSettings,
        run: ShotLensRunContext,
        existingTranslations: [String?]?,
        fallbackRenderedBlocks: [TranslatedBlock]? = nil
    ) {
        // 重新翻译：复用现有 OCR 和语义分组，仅重新调用翻译 API（若已配置云端 API 则直接走云端精译）。
        let retry = { [weak self, weak overlay] in
            guard let self else { return }
            self.startRecognizedTranslationAttempt(
                contentPlan: contentPlan,
                contextTexts: contextTexts,
                overlay: overlay,
                settings: settings,
                run: run,
                existingTranslations: existingTranslations,
                preferCloudOnly: settings.isLLMConfigured,
                fallbackRenderedBlocks: fallbackRenderedBlocks
            )
        }
        overlay?.onRetry = retry
        overlay?.onRetranslate = retry
    }

    private func translateRecognized(
        _ contentPlan: TranslationContentPlan,
        contextTexts: [String],
        overlay: OverlayWindow?,
        settings: TranslationSettings,
        run: ShotLensRunContext,
        attemptID: UUID,
        existingTranslations: [String?]?,
        preferCloudOnly: Bool = false,
        fallbackRenderedBlocks: [TranslatedBlock]? = nil
    ) async {
        overlay?.setProcessing(preferCloudOnly ? "正在云端精译..." : "正在翻译...")

        let sourceLang = "auto"
        let targetLang = "zh-Hans"
        let texts = contentPlan.sourceTexts
        var mergedTranslations = existingTranslations ?? [String?](repeating: nil, count: texts.count)
        if mergedTranslations.count != texts.count {
            mergedTranslations = [String?](repeating: nil, count: texts.count)
        }
        var pendingIndexes = texts.indices.filter { mergedTranslations[$0] == nil }
        var pendingTexts = pendingIndexes.map { texts[$0] }
        if pendingIndexes.isEmpty {
            finishTranslationAttempt(attemptID)
            if let translatedBlocks = contentPlan.applyingAvailable(mergedTranslations), !translatedBlocks.isEmpty {
                overlay?.setTranslatedBlocks(translatedBlocks, completedCount: texts.count, totalCount: texts.count)
            }
            return
        }
        if mergedTranslations.contains(where: { $0 != nil }),
           let existingBlocks = contentPlan.applyingAvailable(mergedTranslations),
           !existingBlocks.isEmpty {
            overlay?.setTranslationProgress(existingBlocks, completedCount: mergedTranslations.compactMap { $0 }.count, totalCount: texts.count)
        }

        let renderedPartial = PartialRenderFlag()
        let translationStartedAt = ProcessInfo.processInfo.systemUptime
        var translationEngineName = "llm_stream"

        // 双轨 1：离线加速优先直出（macOS 15+ 且已装离线包；覆盖全部块时零云端请求、零中途跳字，
        // 若用户同时配了 API，浮框重译按钮显式提示“大模型精译”供按需升级）。
        if !preferCloudOnly,
           AppleTranslationEngine.isOfflineAccelerationEnabled,
           AppleTranslationEngine.shared.hasAnyInstalledPackCached {
            let localDetailed = await AppleTranslationEngine.shared.translateAvailableDetailed(
                pendingTexts,
                to: targetLang,
                onProgress: { [weak overlay] partial in
                    var progressive = mergedTranslations
                    for (offset, index) in pendingIndexes.enumerated() where offset < partial.translations.count {
                        if let value = partial.translations[offset] { progressive[index] = value }
                    }
                    guard let partialBlocks = contentPlan.applyingAvailable(progressive),
                          !partialBlocks.isEmpty else { return }
                    renderedPartial.value = true
                    if renderedPartial.firstRenderUptime == nil {
                        renderedPartial.firstRenderUptime = ProcessInfo.processInfo.systemUptime
                    }
                    overlay?.setTranslationProgress(
                        partialBlocks,
                        completedCount: progressive.compactMap { $0 }.count,
                        totalCount: texts.count
                    )
                }
            )
            if Task.isCancelled {
                finishTranslationAttempt(attemptID)
                return
            }
            if let localDetailed, localDetailed.batch.completedCount > 0 {
                let localResult = localDetailed.batch
                for (offset, index) in pendingIndexes.enumerated() where offset < localResult.translations.count {
                    if let value = localResult.translations[offset] {
                        mergedTranslations[index] = value
                    }
                }
                let localCompleted = mergedTranslations.compactMap { $0 }.count
                let cacheHitTag: String = {
                    if localDetailed.cacheHitCount == 0 { return "none" }
                    return localDetailed.translatedCount == 0 ? "pretranslate_full" : "pretranslate_partial"
                }()
                let pretranslateHitSummary = "\(localDetailed.cacheHitCount)/\(pendingTexts.count)"

                // 离线全部完成，或纯离线用户（未配 API）已有译文时直接收口：
                // 纯离线用户遇到极少数未装语种/特殊符号块原样保底，绝不掉进云端报“API 未配置”。
                let shouldFinishOfflineOnly = localCompleted == texts.count || !settings.isLLMConfigured
                if shouldFinishOfflineOnly {
                    let isPartialOffline = localCompleted < texts.count
                    if isPartialOffline {
                        for index in texts.indices where mergedTranslations[index] == nil {
                            mergedTranslations[index] = texts[index]
                        }
                    }
                    if let localBlocks = contentPlan.applyingAvailable(mergedTranslations) {
                        finishTranslationAttempt(attemptID)
                        let engineTag = localDetailed.translatedCount == 0 && localDetailed.cacheHitCount > 0
                            ? "apple_pretranslate_hit"
                            : "apple_local"
                        overlay?.setRetranslateHint(settings.isLLMConfigured ? "大模型精译" : "重新翻译")
                        configureTranslationRetry(
                            contentPlan: contentPlan,
                            contextTexts: contextTexts,
                            overlay: overlay,
                            settings: settings,
                            run: run,
                            existingTranslations: nil,
                            fallbackRenderedBlocks: localBlocks
                        )
                        let renderDuration = overlay?.setTranslatedBlocks(
                            localBlocks,
                            completedCount: localCompleted,
                            totalCount: texts.count
                        ) ?? 0
                        let transMs = max(0, Int((ProcessInfo.processInfo.systemUptime - translationStartedAt) * 1_000))
                        let firstMs = renderedPartial.firstRenderUptime.map {
                            max(0, Int(($0 - translationStartedAt) * 1_000))
                        } ?? transMs
                        ShotLensLogger.event(
                            "translation_completed",
                            stage: "translation",
                            outcome: isPartialOffline ? "partial" : "success",
                            fields: [
                                "provider": "Apple 离线翻译",
                                "translation_engine": engineTag,
                                "cache_hit": cacheHitTag,
                                "pretranslate_hit": pretranslateHitSummary,
                                "completed_count": String(localCompleted),
                                "total_count": String(texts.count),
                                "duration_ms": String(transMs),
                                "first_result_ms": String(firstMs),
                                "total_duration_ms": String(run.elapsedMilliseconds()),
                                "render_mode": isPartialOffline ? "partial" : "complete",
                                "overflow_count": "0",
                                "render_duration_ms": String(renderDuration)
                            ]
                        )
                        return
                    }
                }

                // 仅部分语种命中离线包且已配置云端 API：先展示已完成块，剩余未装语种继续走云端流式补齐。
                if let partialBlocks = contentPlan.applyingAvailable(mergedTranslations), !partialBlocks.isEmpty {
                    renderedPartial.value = true
                    if renderedPartial.firstRenderUptime == nil {
                        renderedPartial.firstRenderUptime = ProcessInfo.processInfo.systemUptime
                    }
                    overlay?.setTranslationProgress(
                        partialBlocks,
                        completedCount: localCompleted,
                        totalCount: texts.count
                    )
                }
                pendingIndexes = texts.indices.filter { mergedTranslations[$0] == nil }
                pendingTexts = pendingIndexes.map { texts[$0] }
                translationEngineName = "dual_mixed"
            } else if !settings.isLLMConfigured {
                // 纯离线用户框选了本机未安装语言包的外语：明确引导而非继续调用未配置的云端 API。
                finishTranslationAttempt(attemptID)
                let presentation = PipelineFailurePresentation.make(kind: .apiNotConfigured)
                ShotLensLogger.event("translation_offline_pack_missing", level: .warning, stage: "translation", outcome: "failed")
                overlay?.onRetry = { [weak self, weak overlay] in
                    overlay?.requestDismiss()
                    self?.openMainWindow()
                    self?.mainWindowController.showPipelineFailure(presentation)
                }
                overlay?.setFailure(presentation)
                return
            }
        }

        // 双轨 2：云端流式大模型翻译（覆盖未装离线包、macOS 14、不支持语种及用户主动点击“大模型精译/重新翻译”）。
        overlay?.setRetranslateHint("重新翻译")
        let provider = TranslationProviderFactory.create(with: settings)
        ShotLensLogger.event(
            "translation_started",
            stage: "translation",
            fields: [
                "attempt": String(translationAttemptNumber),
                "total_count": String(pendingTexts.count),
                "provider": provider.name,
                "translation_engine": translationEngineName
            ]
        )
        let translationResult: TranslationBatchResult
        do {
            translationResult = try await provider.translateAvailable(
                pendingTexts,
                context: contextTexts,
                from: sourceLang,
                to: targetLang,
                onProgress: { [weak overlay] partial in
                    var progressive = mergedTranslations
                    for (offset, index) in pendingIndexes.enumerated() where offset < partial.translations.count {
                        if let value = partial.translations[offset] { progressive[index] = value }
                    }
                    guard let partialBlocks = contentPlan.applyingAvailable(progressive),
                          !partialBlocks.isEmpty else { return }
                    renderedPartial.value = true
                    if renderedPartial.firstRenderUptime == nil {
                        renderedPartial.firstRenderUptime = ProcessInfo.processInfo.systemUptime
                    }
                    overlay?.setTranslationProgress(
                        partialBlocks,
                        completedCount: progressive.compactMap { $0 }.count,
                        totalCount: texts.count
                    )
                }
            )
            try Task.checkCancellation()
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
            let kind = translationFailureKind(for: error)
            let presentation = PipelineFailurePresentation.make(kind: kind)
            // 云端因限流、超时、断网或返回异常彻底失败时（排除配置/鉴权/模型不存在等需要进设置页修复的错误，
            // 且尊重用户关闭离线加速或主动点击「重新翻译」走云端的意图），若本机已安装系统离线语言包，
            // 自动以零成本端侧离线翻译兜底，避免用户看到整张空白报错。
            let canTryOfflineFallback = !preferCloudOnly
                && presentation.recovery != .openSettings
                && AppleTranslationEngine.isOfflineAccelerationEnabled
                && AppleTranslationEngine.isPlatformSupported
                && AppleTranslationEngine.shared.hasAnyInstalledPackCached
            if canTryOfflineFallback,
               let fallbackResult = await AppleTranslationEngine.shared.translateAvailable(
                   pendingTexts,
                   to: targetLang,
                   onProgress: nil
               ),
               fallbackResult.completedCount > 0,
               !Task.isCancelled {
                for (offset, index) in pendingIndexes.enumerated() where offset < fallbackResult.translations.count {
                    if let value = fallbackResult.translations[offset] {
                        mergedTranslations[index] = value
                    }
                }
                let recoveredCount = fallbackResult.completedCount
                let completedCount = mergedTranslations.compactMap { $0 }.count
                if let fallbackBlocks = contentPlan.applyingAvailable(mergedTranslations),
                   !fallbackBlocks.isEmpty {
                    finishTranslationAttempt(attemptID)
                    let isPartial = completedCount < texts.count
                    if !isPartial {
                        overlay?.setRetranslateHint(settings.isLLMConfigured ? "大模型精译" : "重新翻译")
                    }
                    configureTranslationRetry(
                        contentPlan: contentPlan,
                        contextTexts: contextTexts,
                        overlay: overlay,
                        settings: settings,
                        run: run,
                        existingTranslations: isPartial ? mergedTranslations : nil,
                        fallbackRenderedBlocks: isPartial ? nil : fallbackBlocks
                    )
                    let renderDuration = overlay?.setTranslatedBlocks(
                        fallbackBlocks,
                        completedCount: completedCount,
                        totalCount: texts.count
                    ) ?? 0
                    if isPartial {
                        overlay?.setFailure(
                            PipelineFailurePresentation.make(
                                kind: .partialTranslation,
                                completedCount: completedCount,
                                totalCount: texts.count
                            ),
                            keepsCurrentTranslation: true
                        )
                    }
                    ShotLensLogger.event(
                        "translation_completed",
                        stage: "translation",
                        outcome: isPartial ? "partial" : "success",
                        fields: [
                            "provider": "Apple 离线兜底",
                            "translation_engine": "apple_fallback",
                            "recovered_count": String(recoveredCount),
                            "completed_count": String(completedCount),
                            "total_count": String(texts.count),
                            "duration_ms": String(max(0, Int((ProcessInfo.processInfo.systemUptime - translationStartedAt) * 1_000))),
                            "total_duration_ms": String(run.elapsedMilliseconds()),
                            "render_mode": isPartial ? "partial" : "complete",
                            "overflow_count": "0",
                            "render_duration_ms": String(renderDuration)
                        ]
                    )
                    return
                }
            }
            if Task.isCancelled {
                finishTranslationAttempt(attemptID)
                return
            }
            finishTranslationAttempt(attemptID)
            ShotLensLogger.event("translation_failed", level: .error, stage: "translation", outcome: "failed", error: error)
            if presentation.recovery == .openSettings {
                overlay?.onRetry = { [weak self, weak overlay] in
                    overlay?.requestDismiss()
                    self?.openMainWindow()
                    self?.mainWindowController.showPipelineFailure(presentation)
                }
            }
            // 若是在“大模型精译”升级过程中云端失败，且之前已有可用的离线译文，恢复保留离线译文不让画面变空；
            // 已经渲染在屏幕上的部分译文同样不能被抹掉。
            var keepsExisting = renderedPartial.value || mergedTranslations.contains { $0 != nil }
            if !keepsExisting, let fallbackRenderedBlocks, !fallbackRenderedBlocks.isEmpty {
                overlay?.setRetranslateHint(settings.isLLMConfigured ? "大模型精译" : "重新翻译")
                overlay?.setTranslationProgress(
                    fallbackRenderedBlocks,
                    completedCount: fallbackRenderedBlocks.count,
                    totalCount: texts.count
                )
                keepsExisting = true
            }
            overlay?.setFailure(
                presentation,
                keepsCurrentTranslation: keepsExisting
            )
            return
        }
        for (offset, index) in pendingIndexes.enumerated() where offset < translationResult.translations.count {
            if let value = translationResult.translations[offset] { mergedTranslations[index] = value }
        }
        // 若云端返回部分缺项且用户未禁用离线加速/未指定纯云端重译，且本机已安装系统离线语言包，用端侧离线翻译补齐剩余缺口。
        let remainingMissingIndexes = texts.indices.filter { mergedTranslations[$0] == nil }
        if !remainingMissingIndexes.isEmpty,
           !preferCloudOnly,
           AppleTranslationEngine.isOfflineAccelerationEnabled,
           AppleTranslationEngine.isPlatformSupported,
           AppleTranslationEngine.shared.hasAnyInstalledPackCached,
           let partialFallback = await AppleTranslationEngine.shared.translateAvailable(
               remainingMissingIndexes.map { texts[$0] },
               to: targetLang,
               onProgress: nil
           ),
           partialFallback.completedCount > 0,
           !Task.isCancelled {
            for (offset, index) in remainingMissingIndexes.enumerated() where offset < partialFallback.translations.count {
                if let value = partialFallback.translations[offset] {
                    mergedTranslations[index] = value
                }
            }
            ShotLensLogger.event(
                "translation_offline_fallback_completed",
                stage: "translation",
                outcome: "success",
                fields: [
                    "recovered_count": String(partialFallback.completedCount),
                    "total_count": String(remainingMissingIndexes.count)
                ]
            )
        }
        if Task.isCancelled {
            finishTranslationAttempt(attemptID)
            return
        }
        let completedCount = mergedTranslations.compactMap { $0 }.count
        guard let translatedBlocks = contentPlan.applyingAvailable(mergedTranslations),
              !translatedBlocks.isEmpty else {
            finishTranslationAttempt(attemptID)
            ShotLensLogger.event("translation_result_empty", level: .error, stage: "translation", outcome: "failed", fields: ["completed_count": String(completedCount), "total_count": String(texts.count)])
            overlay?.setFailure(PipelineFailurePresentation.make(kind: .invalidResponse))
            return
        }
        finishTranslationAttempt(attemptID)
        let isPartial = completedCount < texts.count
        configureTranslationRetry(
            contentPlan: contentPlan,
            contextTexts: contextTexts,
            overlay: overlay,
            settings: settings,
            run: run,
            existingTranslations: isPartial ? mergedTranslations : nil
        )
        let renderDuration = overlay?.setTranslatedBlocks(
            translatedBlocks,
            completedCount: completedCount,
            totalCount: texts.count
        ) ?? 0
        if isPartial {
            overlay?.setFailure(
                PipelineFailurePresentation.make(
                    kind: .partialTranslation,
                    completedCount: completedCount,
                    totalCount: texts.count
                ),
                keepsCurrentTranslation: true
            )
        }
        let totalTransMs = max(0, Int((ProcessInfo.processInfo.systemUptime - translationStartedAt) * 1_000))
        let firstResultMs = renderedPartial.firstRenderUptime.map {
            max(0, Int(($0 - translationStartedAt) * 1_000))
        } ?? totalTransMs
        ShotLensLogger.event(
            "translation_completed",
            stage: "translation",
            outcome: isPartial ? "partial" : "success",
            fields: [
                "provider": provider.name,
                "translation_engine": translationEngineName,
                "completed_count": String(completedCount),
                "total_count": String(texts.count),
                "duration_ms": String(totalTransMs),
                "first_result_ms": String(firstResultMs),
                "total_duration_ms": String(run.elapsedMilliseconds()),
                "render_mode": isPartial ? "partial" : "complete",
                "overflow_count": "0",
                "render_duration_ms": String(renderDuration)
            ]
        )
    }

    private func translationFailureKind(for error: Error) -> PipelineFailureKind {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return .networkTimedOut
            case .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost, .dnsLookupFailed:
                return .networkDisconnected
            default:
                return .networkDisconnected
            }
        }
        if let translationError = error as? TranslationError {
            switch translationError {
            case .llmHTTPError(let statusCode) where statusCode >= 500:
                return .serviceUnavailable
            case .llmHTTPError(let statusCode) where statusCode == 401 || statusCode == 403:
                return .authenticationFailed
            case .llmHTTPError(let statusCode) where statusCode == 404:
                return .endpointOrModelNotFound
            case .llmHTTPError(let statusCode) where statusCode == 400 || statusCode == 422:
                return .requestRejected
            case .llmHTTPError(let statusCode) where statusCode == 408:
                return .networkTimedOut
            case .llmHTTPError(let statusCode) where statusCode == 429:
                return .rateLimited
            case .invalidLLMResponse, .llmResponseCountMismatch:
                return .invalidResponse
            case .llmNotConfigured:
                return .apiNotConfigured
            case .invalidLLMEndpoint:
                return .invalidEndpoint
            default:
                break
            }
        }
        return .unknownTranslation
    }

    private func startOCRTranslationAttempt(
        ocrCaptureProvider: LazyOCRCaptureBox,
        displayPixelSize: CGSize,
        overlay: OverlayWindow?,
        settings: TranslationSettings,
        run: ShotLensRunContext,
        onReselect: @escaping @MainActor () -> Void,
        preOCRContext: PreOCRContext? = nil
    ) {
        guard let attemptID = translationAttemptGate.begin() else {
            ShotLensLogger.event("translation_attempt_ignored", level: .warning, stage: "flow", outcome: "duplicate")
            return
        }
        translationAttemptNumber += 1
        activeTranslationTask = Task { [weak self, weak overlay] in
            guard let self else { return }
            await ShotLensLogger.withRun(run) {
                await self.translate(
                    ocrCaptureProvider: ocrCaptureProvider,
                    displayPixelSize: displayPixelSize,
                    overlay: overlay,
                    settings: settings,
                    run: run,
                    attemptID: attemptID,
                    onReselect: onReselect,
                    preOCRContext: preOCRContext
                )
            }
            self.finishTranslationAttempt(attemptID)
        }
    }

    private func startRecognizedTranslationAttempt(
        contentPlan: TranslationContentPlan,
        contextTexts: [String],
        overlay: OverlayWindow?,
        settings: TranslationSettings,
        run: ShotLensRunContext,
        existingTranslations: [String?]?,
        preferCloudOnly: Bool = false,
        fallbackRenderedBlocks: [TranslatedBlock]? = nil
    ) {
        guard let attemptID = translationAttemptGate.begin() else {
            ShotLensLogger.event("translation_attempt_ignored", level: .warning, stage: "translation", outcome: "duplicate")
            return
        }
        translationAttemptNumber += 1
        ShotLensLogger.event("translation_retry_started", stage: "translation", fields: ["attempt": String(translationAttemptNumber)])
        activeTranslationTask = Task { [weak self, weak overlay] in
            guard let self else { return }
            await ShotLensLogger.withRun(run) {
                await self.translateRecognized(
                    contentPlan,
                    contextTexts: contextTexts,
                    overlay: overlay,
                    settings: settings,
                    run: run,
                    attemptID: attemptID,
                    existingTranslations: existingTranslations,
                    preferCloudOnly: preferCloudOnly,
                    fallbackRenderedBlocks: fallbackRenderedBlocks
                )
            }
            self.finishTranslationAttempt(attemptID)
        }
    }

    private func finishTranslationAttempt(_ id: UUID) {
        translationAttemptGate.finish(id)
        if !translationAttemptGate.isRunning {
            activeTranslationTask = nil
        }
    }

    private func cancelActiveTranslation(run: ShotLensRunContext) {
        guard activeTranslationTask != nil || translationAttemptGate.isRunning else { return }
        activeTranslationTask?.cancel()
        activeTranslationTask = nil
        translationAttemptGate.cancel()
        ShotLensLogger.event("translation_cancelled", run: run, stage: "flow", outcome: "cancelled")
    }

    // MARK: - UI 桥接

    @MainActor
    private func showInteractiveOverlay(
        ocrCaptureProvider: LazyOCRCaptureBox,
        displayImage: CGImage,
        selection: CGRect,
        displayScale: CGFloat,
        translationSettings: TranslationSettings,
        run: ShotLensRunContext,
        translationStartedUptime: TimeInterval,
        preOCRContext: PreOCRContext? = nil
    ) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let overlay = OverlayWindow()
            overlay.translationStartedUptime = translationStartedUptime
            var shouldReselect = false
            self.resultOverlay = overlay
            overlay.onDismiss = { [weak self] in
                preOCRContext?.task.cancel()
                self?.cancelActiveTranslation(run: run)
                self?.resultOverlay = nil
                continuation.resume(returning: shouldReselect)
            }
            let reselect: @MainActor () -> Void = { [weak overlay] in
                shouldReselect = true
                overlay?.requestDismiss()
            }
            let retryOCR: () -> Void = { [weak self, weak overlay] in
                guard let self else { return }
                self.startOCRTranslationAttempt(
                    ocrCaptureProvider: ocrCaptureProvider,
                    displayPixelSize: CGSize(width: displayImage.width, height: displayImage.height),
                    overlay: overlay,
                    settings: translationSettings,
                    run: run,
                    onReselect: reselect
                )
            }
            overlay.onRetry = retryOCR
            overlay.onRetranslate = retryOCR
            overlay.show(
                croppedScreenshot: displayImage,
                in: selection,
                displayScale: displayScale
            )
            ShotLensLogger.event(
                "overlay_presented",
                run: run,
                stage: "overlay",
                outcome: "success",
                fields: ["duration_ms": String(run.elapsedMilliseconds())]
            )
            self.startOCRTranslationAttempt(
                ocrCaptureProvider: ocrCaptureProvider,
                displayPixelSize: CGSize(width: displayImage.width, height: displayImage.height),
                overlay: overlay,
                settings: translationSettings,
                run: run,
                onReselect: reselect,
                preOCRContext: preOCRContext
            )
        }
    }
}
