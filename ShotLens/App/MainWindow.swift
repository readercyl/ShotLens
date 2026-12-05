import AppKit
import CoreGraphics
import ServiceManagement

private enum SettingsStyle {
    static let pagePadding: CGFloat = 16
    static let pageVerticalPadding: CGFloat = 14
    static let cardSpacing: CGFloat = 8
    static let cardPadding: CGFloat = 14
    static let cardVerticalPadding: CGFloat = 11
    static let cardCornerRadius: CGFloat = 11
    static let cardOpacity = 0.035
    static let headingSize: CGFloat = 12
    static let headingIconSpacing: CGFloat = 5
    static let headingContentSpacing: CGFloat = 8
    static let rowSpacing: CGFloat = 6
    static let rowHeight: CGFloat = 28
    static let rowLabelSize: CGFloat = 14
    static let rowControlSpacing: CGFloat = 12
    static let controlWidth: CGFloat = 180
    static let switchWidth: CGFloat = 40
    static let switchHeight: CGFloat = 20
    static let switchThumbSize: CGFloat = 16
    static let switchThumbInset: CGFloat = 3
    static let switchOffOpacity = 0.16
    static let switchThumbShadowOpacity = 0.18
    static let switchThumbShadowRadius: CGFloat = 1.5
    static let switchThumbShadowOffset: CGFloat = 1

    static var switchThumbOffset: CGFloat {
        (switchWidth - switchThumbSize) / 2 - switchThumbInset
    }

    static let windowWidth: CGFloat = 430
    static let bottomPadding: CGFloat = 14
    static var cardWidth: CGFloat { windowWidth - 2 * pagePadding }
    static var cardContentWidth: CGFloat { cardWidth - 2 * cardPadding }
}

/// 改标题后让按钮重新按文字宽度布局。
func setSecondaryButtonTitle(_ button: NSButton, _ title: String) {
    button.title = title
    button.invalidateIntrinsicContentSize()
}

/// 次级按钮：白底细描边按钮，宽度跟随标题（左右各 10 pt 内边距），高 22 pt。
final class SecondaryButton: NSButton {
    static let horizontalPadding: CGFloat = 10
    static let buttonHeight: CGFloat = 26

    /// 单个按钮可覆盖的高度与横向内边距（版本行胶囊用 24 / 12）。
    var preferredHeight: CGFloat = SecondaryButton.buttonHeight
    var preferredHorizontalPadding: CGFloat = SecondaryButton.horizontalPadding

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(
            width: base.width + preferredHorizontalPadding * 2,
            height: preferredHeight
        )
    }
}

/// 版本行专用胶囊按键：与主模块的方角控件区分。
func applyPillButtonStyle(_ button: NSButton) {
    applySecondaryButtonStyle(button)
    if let secondary = button as? SecondaryButton {
        secondary.preferredHeight = 22
        secondary.preferredHorizontalPadding = 12
        secondary.invalidateIntrinsicContentSize()
    }
    button.layer?.cornerRadius = 11
    button.layer?.masksToBounds = true
}

/// 次级按钮统一外观：白底、0.5 pt 描边、6 pt 圆角、13 pt 中等字重。
func applySecondaryButtonStyle(_ button: NSButton) {
    button.isBordered = false
    button.wantsLayer = true
    button.layer?.backgroundColor = NSColor.white.cgColor
    button.layer?.cornerRadius = 6
    button.layer?.borderWidth = 0.5
    button.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
    button.font = .systemFont(ofSize: 13, weight: .medium)
    button.contentTintColor = .labelColor
}

final class MainWindowController: NSObject, NSTextFieldDelegate {
    private var applicationDisplayName: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "ShotLens"
    }
    private static let apiDetailsExpandedKey = "ShotLens_API_DetailsExpanded"
    private static let lastAutomaticUpdateCheckKey = "ShotLens_LastAutomaticUpdateCheck"
    private var window: NSWindow?
    private var settingsScrollView: NSScrollView?
    private var settingsStack: NSStackView?
    private var settingsDocument: NSView?
    private var permissionStatusLabel: NSTextField?
    private var apiStatusLabel: NSTextField?
    private var apiStatusDetailLabel: NSTextField?
    private var updateStatusLabel: NSTextField?
    private var pipelineMessageContainer: NSStackView?
    private var pipelineMessageTitleLabel: NSTextField?
    private var pipelineMessageDetailLabel: NSTextField?
    private var launchAtLoginSwitch: SettingsSwitchControl?
    private let checkUpdateButton = SecondaryButton()
    private let toggleAPIButton = SecondaryButton()
    private var apiDetailsContainer: NSStackView?
    private var isApiDetailsExpanded = UserDefaults.standard.bool(forKey: MainWindowController.apiDetailsExpandedKey)
    private let apiEndpointField = NSTextField()
    private let apiKeyField = NSTextField()
    private var apiKeyValue = ""
    private let apiKeyEyeButton = NSButton()
    private var isApiKeyVisible = false
    private var apiKeyAutoRevealed = false
    private let modelField = NSTextField()
    private let modelArrowButton = NSButton()
    private var availableModels: [String] = []

    private enum ConnectionState {
        case notConfigured
        case untested
        case testing
        case available
        case transientFailure
        case unavailable
    }
    private var connectionState: ConnectionState = .untested
    private var connectionDetailText: String?
    private var connectionTestTask: Task<Void, Never>?
    private var modelFetchTask: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?
    private var automaticUpdateCheckTimer: Timer?
    private var availableUpdate: AppUpdate?
    private var didRunLaunchUpdateCheck = false

    private var pendingSave: DispatchWorkItem?
    private var dockSwitch: SettingsSwitchControl?
    private var menuBarSwitch: SettingsSwitchControl?
    private var offlineAccelerationSwitch: SettingsSwitchControl?
    private var offlinePackStatusLabel: NSTextField?
    private let offlinePackActionButton = SecondaryButton()
    private var offlinePackState: AppleTranslationPackState = .notInstalled
    private var offlinePackRefreshTask: Task<Void, Never>?
    private var offlinePackPollTask: Task<Void, Never>?
    private var offlineDownloadPresenterBox: AnyObject?

    /// 偏好是下次启动生效的依据，开关状态以此为准，不读当前运行中的策略。
    private var savedShowsInDock: Bool {
        UserDefaults.standard.object(forKey: AppDelegate.showsInDockKey) as? Bool ?? true
    }

    private var onStartCapture: (() -> Void)?
    private var onOpenPermissions: (() -> Void)?

    override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(settingsDidChange),
            name: TranslationSettings.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(shortcutDidChange),
            name: ShortcutRecorder.hotKeyChangedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appDidBecomeActive),
            name: NSApplication.didBecomeActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(offlineAvailabilityDidChange),
            name: AppleTranslationEngine.didChangeAvailabilityNotification,
            object: nil
        )
    }

    deinit {
        automaticUpdateCheckTimer?.invalidate()
        offlinePackRefreshTask?.cancel()
        offlinePackPollTask?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func show(
        onStartCapture: @escaping () -> Void,
        onOpenPermissions: @escaping () -> Void
    ) {
        self.onStartCapture = onStartCapture
        self.onOpenPermissions = onOpenPermissions

        if window == nil {
            window = makeWindow()
        }

        loadSettings()
        refreshStatus()
        scheduleAutomaticUpdateChecks()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func hide() {
        guard window?.isVisible == true else { return }
        window?.orderOut(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: SettingsStyle.windowWidth, height: 442),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "\(applicationDisplayName) 设置"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none

        let scrollView = NSScrollView()
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.hasVerticalScroller = false
        scrollView.verticalScrollElasticity = .none
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        window.contentView = scrollView
        settingsScrollView = scrollView

        let document = SettingsDocumentView()
        scrollView.documentView = document
        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.distribution = .fill
        root.spacing = SettingsStyle.cardSpacing
        root.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(root)
        settingsStack = root
        settingsDocument = document

        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: SettingsStyle.pagePadding),
            root.topAnchor.constraint(equalTo: document.topAnchor, constant: SettingsStyle.pageVerticalPadding)
        ])

        root.addArrangedSubview(makeHeader())
        let pipelineMessage = makePipelineMessage()
        pipelineMessage.isHidden = true
        pipelineMessageContainer = pipelineMessage
        root.addArrangedSubview(pipelineMessage)
        root.addArrangedSubview(makePermissionCard())
        root.addArrangedSubview(makeShortcutCard())
        root.addArrangedSubview(makeStartupCard())
        if AppleTranslationEngine.isPlatformSupported {
            root.addArrangedSubview(makeOfflineAccelerationCard())
        }
        root.addArrangedSubview(makeAPICard())

        updateAPIExpandedState()
        updateWindowHeight(in: window, animated: false)
        window.center()
        return window
    }

    private func makeHeader() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.widthAnchor.constraint(equalToConstant: SettingsStyle.cardWidth).isActive = true

        let icon = ShotLensGlyphIconView(frame: NSRect(x: 0, y: 0, width: 58, height: 58))
        icon.widthAnchor.constraint(equalToConstant: 58).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 58).isActive = true

        let textStack = NSStackView()
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2

        textStack.addArrangedSubview(label(applicationDisplayName, font: .systemFont(ofSize: 28, weight: .semibold)))
        textStack.addArrangedSubview(makeVersionRow())

        row.addArrangedSubview(icon)
        textStack.heightAnchor.constraint(equalToConstant: 58).isActive = true
        row.addArrangedSubview(textStack)
        return row
    }

    private func makeVersionRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6

        row.addArrangedSubview(label("版本 \(displayVersion)", font: .systemFont(ofSize: 13), color: .secondaryLabelColor))

        let status = label("", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        status.lineBreakMode = .byTruncatingTail
        updateStatusLabel = status
        row.addArrangedSubview(status)

        setSecondaryButtonTitle(checkUpdateButton, "检测新版本")
        applyPillButtonStyle(checkUpdateButton)
        checkUpdateButton.toolTip = "检查新版本"
        checkUpdateButton.target = self
        checkUpdateButton.action = #selector(checkForUpdatesClicked)
        checkUpdateButton.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(checkUpdateButton)

        return row
    }

    private func makePermissionCard() -> NSView {
        let card = makeCard(title: "权限", symbol: "lock.shield")
        let status = label("", font: .systemFont(ofSize: 13, weight: .medium))
        permissionStatusLabel = status

        let button = SecondaryButton(title: "打开设置", target: self, action: #selector(openPermissionsClicked))
        applySecondaryButtonStyle(button)

        let rightControl = makeRightControlContainer(width: SettingsStyle.controlWidth)
        let rightSpacer = NSView()
        rightSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rightControl.addArrangedSubview(rightSpacer)
        rightControl.addArrangedSubview(status)
        rightControl.addArrangedSubview(button)

        card.addArrangedSubview(makeSettingsRow("屏幕录制权限", control: rightControl))
        return card
    }

    private func makeStartupCard() -> NSView {
        let card = makeCard(title: "启动", symbol: "power")

        let launchSwitch = SettingsSwitchControl(frame: .zero)
        launchSwitch.isOn = launchAtLoginEnabled
        launchSwitch.onChange = { [weak self] in
            self?.launchAtLoginChanged()
        }
        launchAtLoginSwitch = launchSwitch

        let menuBarSwitch = SettingsSwitchControl(frame: .zero)
        menuBarSwitch.isOn = AppDelegate.showsInMenuBar
        menuBarSwitch.onChange = { [weak self, weak menuBarSwitch] in
            guard let self, let menuBarSwitch else { return }
            guard menuBarSwitch.isOn || savedShowsInDock else {
                menuBarSwitch.isOn = true
                showPipelineMessage("至少保留一个入口", detail: "Dock 和菜单栏不能同时关闭。")
                return
            }
            AppDelegate.shared?.setMenuBarVisibility(menuBarSwitch.isOn)
        }
        self.menuBarSwitch = menuBarSwitch

        let dockSwitch = SettingsSwitchControl(frame: .zero)
        dockSwitch.isOn = savedShowsInDock
        dockSwitch.onChange = { [weak self, weak dockSwitch] in
            guard let self, let dockSwitch else { return }
            // Dock 与菜单栏至少保留一个入口，否则重启后既没有图标也没有菜单。
            guard dockSwitch.isOn || AppDelegate.showsInMenuBar else {
                dockSwitch.isOn = true
                showPipelineMessage("至少保留一个入口", detail: "Dock 和菜单栏不能同时关闭。")
                return
            }
            // 运行时切换激活策略会让应用掉一次前台（WindowServer 重新注册进程），
            // 因此只保存偏好，重新启动后按新偏好生效。
            UserDefaults.standard.set(dockSwitch.isOn, forKey: AppDelegate.showsInDockKey)
        }
        self.dockSwitch = dockSwitch
        card.addArrangedSubview(makeSwitchRow("在菜单栏显示", control: menuBarSwitch))
        card.addArrangedSubview(makeSwitchRow("在 Dock 中显示", control: dockSwitch))
        card.addArrangedSubview(label("重新启动后生效", font: .systemFont(ofSize: 11), color: .secondaryLabelColor))
        if isDevelopmentBuild {
            card.addArrangedSubview(makeSettingsRow("开机自动启动", control: makeManagedValueBlock("由正式版管理")))
        } else {
            card.addArrangedSubview(makeSwitchRow("开机自动启动", control: launchSwitch))
        }
        return card
    }

    /// 只读值块：白底、0.5 pt 描边、13 pt 中等字重、宽 180、高 26。
    private func makeManagedValueBlock(_ text: String) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.white.cgColor
        container.layer?.cornerRadius = 6
        container.layer?.borderWidth = 0.5
        container.layer?.borderColor = NSColor.black.withAlphaComponent(0.10).cgColor
        let value = label(text, font: .systemFont(ofSize: 13, weight: .medium), color: .secondaryLabelColor)
        value.alignment = .center
        value.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(value)
        NSLayoutConstraint.activate([
            container.widthAnchor.constraint(equalToConstant: SettingsStyle.controlWidth),
            container.heightAnchor.constraint(equalToConstant: 26),
            value.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            value.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    private func makeSwitchRow(_ title: String, control: SettingsSwitchControl) -> NSView {
        control.toolTip = title
        control.setAccessibilityLabel(title)
        return makeSettingsRow(title, control: control)
    }

    private func makeSettingsRow(_ title: String, control: NSView) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 0
        row.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true
        row.heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsStyle.rowHeight).isActive = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.widthAnchor.constraint(greaterThanOrEqualToConstant: SettingsStyle.rowControlSpacing).isActive = true
        row.addArrangedSubview(label(title, font: .systemFont(ofSize: SettingsStyle.rowLabelSize, weight: .medium)))
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(control)
        return row
    }

    private func makeOfflineAccelerationCard() -> NSView {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true
        headerRow.heightAnchor.constraint(greaterThanOrEqualToConstant: SettingsStyle.rowHeight).isActive = true

        headerRow.addArrangedSubview(makeSectionHeading("离线加速", symbol: "bolt.fill"))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)

        let status = label("", font: .systemFont(ofSize: 13, weight: .medium), color: .secondaryLabelColor)
        offlinePackStatusLabel = status
        headerRow.addArrangedSubview(status)

        applySecondaryButtonStyle(offlinePackActionButton)
        setSecondaryButtonTitle(offlinePackActionButton, "下载")
        offlinePackActionButton.target = self
        offlinePackActionButton.action = #selector(offlinePackActionClicked)
        headerRow.addArrangedSubview(offlinePackActionButton)

        let offlineSwitch = SettingsSwitchControl(frame: .zero)
        offlineSwitch.toolTip = "本地离线翻译"
        offlineSwitch.setAccessibilityLabel("本地离线翻译")
        offlineSwitch.isOn = AppleTranslationEngine.isOfflineAccelerationEnabled
        offlineSwitch.onChange = { [weak offlineSwitch] in
            guard let offlineSwitch else { return }
            AppleTranslationEngine.isOfflineAccelerationEnabled = offlineSwitch.isOn
            if offlineSwitch.isOn {
                AppleTranslationEngine.shared.refreshAvailabilityAndPrewarm()
            }
        }
        offlineSwitch.isHidden = true
        offlineAccelerationSwitch = offlineSwitch
        headerRow.addArrangedSubview(offlineSwitch)

        let card = makeCard(header: headerRow)
        card.setCustomSpacing(0, after: headerRow)
        return card
    }

    private func makeShortcutCard() -> NSView {
        let card = makeCard(title: "快捷键", symbol: "keyboard")
        let recorder = ShortcutRecorder(frame: NSRect(x: 0, y: 0, width: SettingsStyle.controlWidth, height: 32))
        recorder.widthAnchor.constraint(equalToConstant: SettingsStyle.controlWidth).isActive = true
        recorder.heightAnchor.constraint(equalToConstant: 32).isActive = true
        card.addArrangedSubview(makeSettingsRow("截图翻译", control: recorder))
        return card
    }

    private func makeAPICard() -> NSView {
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true

        headerRow.addArrangedSubview(makeSectionHeading("API 信息", symbol: "network"))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        headerRow.addArrangedSubview(spacer)
        let status = label("", font: .systemFont(ofSize: 13, weight: .medium), color: .secondaryLabelColor)
        apiStatusLabel = status
        headerRow.addArrangedSubview(status)
        applySecondaryButtonStyle(toggleAPIButton)
        toggleAPIButton.target = self
        toggleAPIButton.action = #selector(toggleAPIExpandedClicked)
        headerRow.addArrangedSubview(toggleAPIButton)
        let card = makeCard(header: headerRow)

        let statusDetail = label("", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        statusDetail.lineBreakMode = .byWordWrapping
        statusDetail.maximumNumberOfLines = 2
        statusDetail.preferredMaxLayoutWidth = SettingsStyle.cardContentWidth
        statusDetail.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true
        statusDetail.isHidden = true
        apiStatusDetailLabel = statusDetail
        card.addArrangedSubview(statusDetail)

        configureField(apiEndpointField, placeholder: "")
        configureField(modelField, placeholder: "")

        let details = NSStackView()
        details.orientation = .vertical
        details.alignment = .leading
        details.distribution = .fill
        details.spacing = SettingsStyle.rowSpacing
        details.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true
        apiDetailsContainer = details

        let actionRow = NSStackView()
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8
        actionRow.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true
        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let clearButton = SecondaryButton(title: "清空", target: self, action: #selector(clearAPISettingsClicked))
        applySecondaryButtonStyle(clearButton)
        clearButton.widthAnchor.constraint(equalToConstant: 68).isActive = true
        let testButton = SecondaryButton(title: "测试", target: self, action: #selector(testConnectionClicked))
        applySecondaryButtonStyle(testButton)
        testButton.widthAnchor.constraint(equalToConstant: 68).isActive = true
        actionRow.addArrangedSubview(actionSpacer)
        actionRow.addArrangedSubview(clearButton)
        actionRow.addArrangedSubview(testButton)

        details.addArrangedSubview(fieldRow("地址", field: apiEndpointField))
        details.addArrangedSubview(apiKeyFieldRow())
        details.addArrangedSubview(modelFieldRow())
        details.addArrangedSubview(actionRow)

        card.addArrangedSubview(details)
        return card
    }

    private func makePipelineMessage() -> NSStackView {
        let container = NSStackView()
        container.orientation = .vertical
        container.alignment = .leading
        container.distribution = .fill
        container.widthAnchor.constraint(equalToConstant: SettingsStyle.cardWidth).isActive = true
        container.wantsLayer = true
        container.layer?.cornerRadius = 11
        container.spacing = 3
        container.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        container.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.08).cgColor
        container.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.28).cgColor

        let title = label("", font: .systemFont(ofSize: 13, weight: .semibold), color: .labelColor)
        let detail = label("", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        detail.lineBreakMode = .byWordWrapping
        detail.maximumNumberOfLines = 2
        detail.preferredMaxLayoutWidth = 374
        title.widthAnchor.constraint(equalToConstant: 374).isActive = true
        detail.widthAnchor.constraint(equalToConstant: 374).isActive = true
        pipelineMessageTitleLabel = title
        pipelineMessageDetailLabel = detail
        container.addArrangedSubview(title)
        container.addArrangedSubview(detail)
        return container
    }

    private func makeCard(title: String, symbol: String) -> NSStackView {
        makeCard(header: makeSectionHeading(title, symbol: symbol))
    }

    private func makeCard(header: NSView) -> NSStackView {
        let card = SettingsCardStackView()
        card.orientation = .vertical
        card.alignment = .leading
        card.distribution = .fill
        card.spacing = SettingsStyle.rowSpacing
        let hPadding = SettingsStyle.cardPadding
        let vPadding = SettingsStyle.cardVerticalPadding
        card.edgeInsets = NSEdgeInsets(top: vPadding, left: hPadding, bottom: vPadding, right: hPadding)
        card.wantsLayer = true
        card.updateBackground()
        card.layer?.cornerRadius = SettingsStyle.cardCornerRadius
        card.widthAnchor.constraint(equalToConstant: SettingsStyle.cardWidth).isActive = true
        card.addArrangedSubview(header)
        card.setCustomSpacing(SettingsStyle.headingContentSpacing, after: header)
        return card
    }

    private func makeSectionHeading(_ title: String, symbol: String) -> NSView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: SettingsStyle.headingSize, weight: .semibold))
        icon.contentTintColor = .secondaryLabelColor

        let heading = NSStackView(views: [
            icon, label(title, font: .systemFont(ofSize: SettingsStyle.headingSize, weight: .semibold), color: .secondaryLabelColor)
        ])
        heading.orientation = .horizontal
        heading.alignment = .centerY
        heading.spacing = SettingsStyle.headingIconSpacing
        return heading
    }

    private func makeRightControlContainer(width: CGFloat) -> NSStackView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.widthAnchor.constraint(equalToConstant: width).isActive = true
        return row
    }

    private func configureField(_ field: NSTextField, placeholder: String) {
        field.placeholderString = placeholder
        field.font = .systemFont(ofSize: 13)
        field.delegate = self
        field.bezelStyle = .roundedBezel
        field.heightAnchor.constraint(equalToConstant: 28).isActive = true
    }

    private func apiKeyFieldRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true

        let titleLabel = label("Key", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        titleLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true

        // 普通 NSTextField，不触发系统密码提示
        apiKeyField.font = .systemFont(ofSize: 13)
        apiKeyField.delegate = self
        apiKeyField.bezelStyle = .roundedBezel
        apiKeyField.cell?.wraps = false
        apiKeyField.cell?.isScrollable = true
        apiKeyField.usesSingleLineMode = true
        apiKeyField.lineBreakMode = .byTruncatingTail
        apiKeyField.translatesAutoresizingMaskIntoConstraints = false

        // 外层容器 318×28
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 318).isActive = true
        container.heightAnchor.constraint(equalToConstant: 28).isActive = true

        // 文本框 284，图标点击区 28，间距 6
        container.addSubview(apiKeyField)
        NSLayoutConstraint.activate([
            apiKeyField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            apiKeyField.widthAnchor.constraint(equalToConstant: 284),
            apiKeyField.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            apiKeyField.heightAnchor.constraint(equalToConstant: 28),
        ])

        // 眼图标
        apiKeyEyeButton.bezelStyle = .inline
        apiKeyEyeButton.isBordered = false
        apiKeyEyeButton.imagePosition = .imageOnly
        apiKeyEyeButton.target = self
        apiKeyEyeButton.action = #selector(toggleApiKeyVisibility)
        apiKeyEyeButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(apiKeyEyeButton)
        NSLayoutConstraint.activate([
            apiKeyEyeButton.leadingAnchor.constraint(equalTo: apiKeyField.trailingAnchor, constant: 6),
            apiKeyEyeButton.widthAnchor.constraint(equalToConstant: 28),
            apiKeyEyeButton.heightAnchor.constraint(equalToConstant: 28),
            apiKeyEyeButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        updateApiKeyEyeIcon()

        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(container)
        return row
    }

    @objc private func toggleApiKeyVisibility() {
        apiKeyAutoRevealed = false
        isApiKeyVisible.toggle()
        updateApiKeyDisplay()
        updateApiKeyEyeIcon()
    }

    private func updateApiKeyDisplay() {
        apiKeyField.stringValue = isApiKeyVisible
            ? apiKeyValue
            : String(repeating: "•", count: apiKeyValue.count)
    }

    private func updateApiKeyEyeIcon() {
        let symbolName = isApiKeyVisible ? "eye.slash" : "eye"
        let label = isApiKeyVisible ? "隐藏 API Key" : "显示 API Key"
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        apiKeyEyeButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?.withSymbolConfiguration(config)
        apiKeyEyeButton.toolTip = label
        apiKeyEyeButton.setAccessibilityLabel(label)
    }

    func controlTextDidBeginEditing(_ obj: Notification) {
        // 点击密文 Key 输入框时自动显示明文
        if obj.object as? NSTextField === apiKeyField, !isApiKeyVisible {
            isApiKeyVisible = true
            apiKeyAutoRevealed = true
            updateApiKeyDisplay()
            updateApiKeyEyeIcon()
        }
    }


    private func modelFieldRow() -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true

        let titleLabel = label("模型", font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        titleLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true

        // 外层容器 318×28
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.widthAnchor.constraint(equalToConstant: 318).isActive = true
        container.heightAnchor.constraint(equalToConstant: 28).isActive = true

        // 文本框 284，箭头点击区 28，间距 6
        modelField.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(modelField)
        NSLayoutConstraint.activate([
            modelField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            modelField.widthAnchor.constraint(equalToConstant: 284),
            modelField.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            modelField.heightAnchor.constraint(equalToConstant: 28),
        ])

        // 下拉箭头
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        modelArrowButton.bezelStyle = .inline
        modelArrowButton.isBordered = false
        modelArrowButton.imagePosition = .imageOnly
        modelArrowButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?.withSymbolConfiguration(config)
        modelArrowButton.target = self
        modelArrowButton.action = #selector(modelArrowClicked)
        modelArrowButton.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(modelArrowButton)
        NSLayoutConstraint.activate([
            modelArrowButton.leadingAnchor.constraint(equalTo: modelField.trailingAnchor, constant: 6),
            modelArrowButton.widthAnchor.constraint(equalToConstant: 28),
            modelArrowButton.heightAnchor.constraint(equalToConstant: 28),
            modelArrowButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        setArrowExpanded(false)

        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(container)
        return row
    }

    private func fieldRow(_ title: String, field: NSTextField) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.widthAnchor.constraint(equalToConstant: SettingsStyle.cardContentWidth).isActive = true

        let titleLabel = label(title, font: .systemFont(ofSize: 13), color: .secondaryLabelColor)
        titleLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true
        field.widthAnchor.constraint(equalToConstant: 318).isActive = true

        row.addArrangedSubview(titleLabel)
        row.addArrangedSubview(field)
        return row
    }

    private func label(_ text: String, font: NSFont, color: NSColor = .labelColor) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = font
        field.textColor = color
        return field
    }

    private func updateAPIExpandedState() {
        apiDetailsContainer?.isHidden = !isApiDetailsExpanded
        setSecondaryButtonTitle(toggleAPIButton, isApiDetailsExpanded ? "收起" : "展开")
    }

    private func updateWindowHeight(in newWindow: NSWindow? = nil, animated: Bool) {
        guard let window = newWindow ?? window, let settingsStack, let settingsDocument else { return }
        settingsStack.layoutSubtreeIfNeeded()
        let contentHeight = ceil(settingsStack.fittingSize.height) + SettingsStyle.pageVerticalPadding + SettingsStyle.bottomPadding
        settingsDocument.setFrameSize(NSSize(width: SettingsStyle.windowWidth, height: contentHeight))
        let screenFrame = (window.screen ?? NSScreen.main)?.visibleFrame
        let idealHeight = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: SettingsStyle.windowWidth, height: contentHeight)).height
        let maxHeight = screenFrame.map { max(360, $0.height - 32) } ?? idealHeight
        let targetHeight = min(idealHeight, maxHeight)
        let needsScrolling = idealHeight > maxHeight + 0.5
        if let scrollView = settingsScrollView {
            scrollView.hasVerticalScroller = needsScrolling
            scrollView.verticalScrollElasticity = needsScrolling ? .automatic : .none
        }
        var frame = window.frame
        if abs(frame.height - targetHeight) > 0.5 {
            frame.origin.y += frame.height - targetHeight
            if let screenFrame {
                frame.origin.y = max(screenFrame.minY, frame.origin.y)
            }
            frame.size.height = targetHeight
            window.setFrame(frame, display: true, animate: animated)
        }
        if !needsScrolling, let scrollView = settingsScrollView {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private var displayVersion: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let normalized = shortVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalized, !normalized.isEmpty else { return "v1.0" }
        if normalized.hasPrefix("v") { return normalized }
        if normalized.hasPrefix("V") { return "v\(normalized.dropFirst())" }
        return "v\(normalized)"
    }

    /// 开发版不注册开机启动，避免覆盖正式版的登录项；与 MonoList 口径一致。
    private var isDevelopmentBuild: Bool {
        Bundle.main.bundleIdentifier == "com.qingcheng.shotlens.mac.development"
    }

    private var launchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func loadSettings() {
        let settings = TranslationSettings.load()
        apiEndpointField.stringValue = settings.apiEndpoint
        apiKeyValue = settings.apiKey
        if !settings.isLLMConfigured {
            isApiDetailsExpanded = true
        }
        isApiKeyVisible = false
        apiKeyAutoRevealed = false
        updateApiKeyDisplay()
        updateApiKeyEyeIcon()
        modelField.stringValue = settings.model
        launchAtLoginSwitch?.isOn = launchAtLoginEnabled
        dockSwitch?.isOn = savedShowsInDock
        menuBarSwitch?.isOn = AppDelegate.showsInMenuBar

        // 不自动测试，等用户手动点击「测试」按钮
        connectionState = .untested
        connectionDetailText = nil
        updateAPIExpandedState()
        updateWindowHeight(animated: false)
        refreshStatus()
    }

    private func refreshStatus() {
        if CGPreflightScreenCaptureAccess() {
            permissionStatusLabel?.stringValue = "● 已开启"
            permissionStatusLabel?.textColor = .systemGreen
        } else {
            permissionStatusLabel?.stringValue = "● 未开启"
            permissionStatusLabel?.textColor = .systemOrange
        }

        switch connectionState {
        case .notConfigured:
            apiStatusLabel?.stringValue = "● 未配置"
            apiStatusLabel?.textColor = .secondaryLabelColor
        case .untested:
            let settings = currentDraftSettings()
            if !settings.isLLMConfigured {
                apiStatusLabel?.stringValue = "● 未配置"
            } else {
                apiStatusLabel?.stringValue = "● 自定义 API"
            }
            apiStatusLabel?.textColor = .secondaryLabelColor
        case .testing:
            apiStatusLabel?.stringValue = "● 测试中…"
            apiStatusLabel?.textColor = .secondaryLabelColor
        case .available:
            apiStatusLabel?.stringValue = "● 可用"
            apiStatusLabel?.textColor = .systemGreen
        case .transientFailure:
            apiStatusLabel?.stringValue = "● 暂时不可用"
            apiStatusLabel?.textColor = .systemOrange
        case .unavailable:
            apiStatusLabel?.stringValue = "● 不可用"
            apiStatusLabel?.textColor = .systemRed
        }
        apiStatusDetailLabel?.stringValue = connectionDetailText ?? ""
        apiStatusDetailLabel?.isHidden = connectionDetailText?.isEmpty != false
        refreshOfflineAccelerationUI()
        updateWindowHeight(animated: false)
    }

    @objc private func offlineAvailabilityDidChange() {
        refreshOfflineAccelerationUI()
    }

    private func refreshOfflineAccelerationUI() {
        guard AppleTranslationEngine.isPlatformSupported else { return }
        offlineAccelerationSwitch?.isOn = AppleTranslationEngine.isOfflineAccelerationEnabled

        if offlinePackState != .downloading {
            offlinePackState = AppleTranslationEngine.shared.isEnglishInstalledCached ? .installed : .notInstalled
        }
        applyOfflinePackUIState()

        offlinePackRefreshTask?.cancel()
        offlinePackRefreshTask = Task { [weak self] in
            let state = await AppleTranslationEngine.shared.queryEnglishPackState()
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                // 若系统已安装完成，必须退出下载中状态，避免永久卡在“下载中…”。
                if state == .installed || self.offlinePackState != .downloading {
                    if state == .installed {
                        self.offlinePackPollTask?.cancel()
                        self.offlinePackPollTask = nil
                    }
                    self.offlinePackState = state
                    self.applyOfflinePackUIState()
                }
            }
        }
    }

    private func startPollingOfflinePackInstalled() {
        offlinePackPollTask?.cancel()
        offlinePackPollTask = Task { [weak self] in
            for _ in 0..<30 {
                guard !Task.isCancelled, let self else { return }
                let state = await AppleTranslationEngine.shared.queryEnglishPackState()
                if Task.isCancelled { return }
                if state == .installed {
                    await MainActor.run {
                        self.offlinePackState = .installed
                        self.applyOfflinePackUIState()
                        self.offlinePackPollTask = nil
                    }
                    return
                }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await MainActor.run {
                if self.offlinePackState == .downloading {
                    self.offlinePackState = AppleTranslationEngine.shared.isEnglishInstalledCached ? .installed : .notInstalled
                    self.applyOfflinePackUIState()
                }
                self.offlinePackPollTask = nil
            }
        }
    }

    private func applyOfflinePackUIState() {
        switch offlinePackState {
        case .installed:
            offlinePackStatusLabel?.stringValue = "● 已就绪"
            offlinePackStatusLabel?.textColor = .systemGreen
            offlinePackActionButton.isHidden = true
            offlineAccelerationSwitch?.isHidden = false
            offlineAccelerationSwitch?.isOn = AppleTranslationEngine.isOfflineAccelerationEnabled
        case .downloading:
            offlinePackStatusLabel?.stringValue = "● 下载中…"
            offlinePackStatusLabel?.textColor = .secondaryLabelColor
            offlinePackActionButton.isHidden = true
            offlineAccelerationSwitch?.isHidden = true
        case .notInstalled:
            offlinePackStatusLabel?.stringValue = "● 未下载"
            offlinePackStatusLabel?.textColor = .secondaryLabelColor
            setSecondaryButtonTitle(offlinePackActionButton, "下载")
            offlinePackActionButton.isHidden = false
            offlinePackActionButton.isEnabled = true
            offlineAccelerationSwitch?.isHidden = true
        case .unsupportedOS:
            break
        }
        if window != nil {
            updateWindowHeight(animated: false)
        }
    }

    @MainActor
    @objc private func offlinePackActionClicked() {
        if offlinePackState == .installed {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        #if canImport(Translation)
        if #available(macOS 15.0, *), let containerView = settingsDocument {
            offlinePackPollTask?.cancel()
            offlinePackState = .downloading
            applyOfflinePackUIState()
            let presenter: AppleTranslationDownloadPresenter
            if let existing = offlineDownloadPresenterBox as? AppleTranslationDownloadPresenter {
                presenter = existing
            } else {
                presenter = AppleTranslationDownloadPresenter()
                offlineDownloadPresenterBox = presenter
            }
            // 安全超时：若窗口关闭或系统弹窗未回调，最多 20 秒后根据真实状态恢复按钮，绝不永久卡死。
            let sheetWatchdog = Task { @MainActor [weak self, weak presenter] in
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard !Task.isCancelled, let self, self.offlinePackState == .downloading else { return }
                presenter?.cancelPending()
                let state = await AppleTranslationEngine.shared.queryEnglishPackState()
                if !Task.isCancelled && self.offlinePackState == .downloading {
                    self.offlinePackState = state
                    self.applyOfflinePackUIState()
                }
            }
            presenter.requestDownload(in: containerView) { [weak self] success in
                sheetWatchdog.cancel()
                guard let self else { return }
                if success {
                    // prepareTranslation 确认后系统后台异步下载，持续轮询直至真实变为 installed，避免先闪“已就绪”又退回“未下载”。
                    self.offlinePackState = .downloading
                    self.applyOfflinePackUIState()
                    self.startPollingOfflinePackInstalled()
                } else {
                    self.offlinePackState = .notInstalled
                    self.applyOfflinePackUIState()
                    self.refreshOfflineAccelerationUI()
                }
            }
            return
        }
        #endif
        if let url = URL(string: "x-apple.systempreferences:com.apple.Localization-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func currentDraftSettings() -> TranslationSettings {
        TranslationSettings(
            apiEndpoint: apiEndpointField.stringValue,
            apiKey: apiKeyValue,
            model: modelField.stringValue
        )
    }

    private func saveSettingsSoon() {
        pendingSave?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if !self.currentDraftSettings().save() {
                self.showPipelineMessage("无法保存 API Key", detail: "钥匙串写入失败，原有 Key 未被覆盖。")
            }
            self.refreshStatus()
        }
        pendingSave = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: workItem)
    }

    @objc private func startCaptureClicked() {
        hidePipelineMessage()
        flushPendingSave()
        onStartCapture?()
    }

    /// 强制保存当前草稿设置，确保翻译时 UserDefaults 是最新的
    func flushPendingSave() {
        pendingSave?.perform()
        pendingSave?.cancel()
        pendingSave = nil
    }

    @objc private func openPermissionsClicked() {
        onOpenPermissions?()
    }

    @objc private func launchAtLoginChanged() {
        guard !isDevelopmentBuild else {
            launchAtLoginSwitch?.isOn = launchAtLoginEnabled
            return
        }
        let shouldEnable = launchAtLoginSwitch?.isOn == true
        do {
            if shouldEnable {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            launchAtLoginSwitch?.isOn = launchAtLoginEnabled
            ShotLensLogger.event("launch_at_login_update_failed", level: .error, stage: "settings", outcome: "failed", error: error)
            showPipelineMessage("无法更新开机启动", detail: "系统没有接受此设置，请稍后再试。")
        }
    }

    @objc private func testConnectionClicked() {
        connectionTestTask?.cancel()
        syncAPIKeyDraftFromField()
        flushPendingSave()
        // 先无条件显示"测试中…"，让用户感知按钮已被触发
        connectionState = .testing
        refreshStatus()
        testConnection()
    }

    @objc private func clearAPISettingsClicked() {
        pendingSave?.cancel()
        connectionTestTask?.cancel()
        connectionTestTask = nil
        modelFetchTask?.cancel()
        modelFetchTask = nil
        if !TranslationSettings.clearSavedConfiguration() {
            showPipelineMessage("无法清空 API Key", detail: "钥匙串没有接受删除请求，请稍后再试。")
        }
        connectionState = .untested
        connectionDetailText = nil
        availableModels = []
        apiKeyValue = ""
        isApiKeyVisible = false
        apiKeyAutoRevealed = false
        loadSettings()
        refreshStatus()
    }

    @objc private func toggleAPIExpandedClicked() {
        isApiDetailsExpanded.toggle()
        UserDefaults.standard.set(isApiDetailsExpanded, forKey: Self.apiDetailsExpandedKey)
        updateAPIExpandedState()
        refreshStatus()
        if isApiDetailsExpanded,
           settingsScrollView?.hasVerticalScroller == true,
           let details = apiDetailsContainer {
            DispatchQueue.main.async {
                details.scrollToVisible(details.bounds)
            }
        }
    }

    // MARK: - 更新检查

    /// 版本行只保留一个动作按钮：无更新时检测，有更新时升级。
    private func setVersionAction(installing: Bool) {
        if installing {
            setSecondaryButtonTitle(checkUpdateButton, "升级")
            checkUpdateButton.target = self
            checkUpdateButton.action = #selector(installUpdateClicked)
        } else {
            setSecondaryButtonTitle(checkUpdateButton, "检测新版本")
            checkUpdateButton.target = self
            checkUpdateButton.action = #selector(checkForUpdatesClicked)
        }
    }

    @objc private func checkForUpdatesClicked() {
        startUpdateCheck(showsProgress: true, automaticallyInstalls: false)
    }

    private func startUpdateCheck(showsProgress: Bool, automaticallyInstalls: Bool) {
        updateTask?.cancel()
        availableUpdate = nil
        setVersionAction(installing: false)
        if showsProgress {
            checkUpdateButton.isEnabled = false
            setSecondaryButtonTitle(checkUpdateButton, "检测中…")
            updateStatusLabel?.stringValue = "检查中…"
            updateStatusLabel?.textColor = .secondaryLabelColor
        }

        updateTask = Task { [weak self] in
            let result = await AppUpdater().checkForUpdate()
            guard !Task.isCancelled, let controller = self else { return }
            await MainActor.run {
                controller.applyUpdateCheckResult(
                    result,
                    showsProgress: showsProgress,
                    automaticallyInstalls: automaticallyInstalls
                )
            }
        }
    }

    private func applyUpdateCheckResult(
        _ result: AppUpdateCheckResult,
        showsProgress: Bool,
        automaticallyInstalls: Bool
    ) {
        updateTask = nil
        if showsProgress {
            checkUpdateButton.isEnabled = true
            setSecondaryButtonTitle(checkUpdateButton, "检测新版本")
        }
        switch result {
        case .available(let update):
            availableUpdate = update
            updateStatusLabel?.stringValue = "发现 \(update.version)"
            updateStatusLabel?.textColor = .systemGreen
            setVersionAction(installing: true)
            if automaticallyInstalls, AppUpdater.canAutomaticallyInstall() {
                beginInstalling(update)
            }
        case .upToDate:
            guard showsProgress else { return }
            availableUpdate = nil
            updateStatusLabel?.stringValue = "已是最新版"
            updateStatusLabel?.textColor = .secondaryLabelColor
            setVersionAction(installing: false)
        case .failed(let message):
            guard showsProgress else { return }
            availableUpdate = nil
            updateStatusLabel?.stringValue = message
            updateStatusLabel?.textColor = .systemOrange
            setVersionAction(installing: false)
        }
    }

    private func scheduleAutomaticUpdateChecks() {
        if !didRunLaunchUpdateCheck {
            didRunLaunchUpdateCheck = true
            UserDefaults.standard.set(Date(), forKey: Self.lastAutomaticUpdateCheckKey)
            startUpdateCheck(showsProgress: false, automaticallyInstalls: true)
        }
        guard automaticUpdateCheckTimer == nil else { return }
        automaticUpdateCheckTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { [weak self] _ in
            self?.performAutomaticUpdateCheckIfNeeded()
        }
    }

    private func performAutomaticUpdateCheckIfNeeded() {
        guard updateTask == nil, availableUpdate == nil else { return }
        let defaults = UserDefaults.standard
        let lastCheckedAt = defaults.object(forKey: Self.lastAutomaticUpdateCheckKey) as? Date
        let now = Date()
        guard AppUpdater.shouldAutomaticallyCheck(lastCheckedAt: lastCheckedAt, now: now) else { return }
        defaults.set(now, forKey: Self.lastAutomaticUpdateCheckKey)
        startUpdateCheck(showsProgress: false, automaticallyInstalls: false)
    }

    @objc private func installUpdateClicked() {
        guard let update = availableUpdate else { return }
        beginInstalling(update)
    }

    private func beginInstalling(_ update: AppUpdate) {
        checkUpdateButton.isEnabled = false
        updateStatusLabel?.stringValue = "下载中…"
        updateStatusLabel?.textColor = .secondaryLabelColor

        updateTask?.cancel()
        updateTask = Task { [weak self] in
            do {
                let updater = AppUpdater()
                let dmgURL = try await updater.download(update)
                guard !Task.isCancelled, let controller = self else { return }
                await MainActor.run {
                    do {
                        controller.updateStatusLabel?.stringValue = "安装中…"
                        try updater.installDownloadedUpdate(from: dmgURL)
                    } catch {
                        // 安装未开始就失败：清掉残留安装包，并显示真实原因
                        try? FileManager.default.removeItem(at: dmgURL)
                        let reason = (error as? AppUpdaterError)?.errorDescription ?? "无法启动安装程序"
                        controller.showUpdateInstallFailure(reason: reason)
                    }
                }
            } catch {
                guard let controller = self else { return }
                await MainActor.run {
                    let reason = (error as? AppUpdaterError)?.errorDescription ?? "下载连接中断"
                    controller.showUpdateInstallFailure(reason: reason)
                }
            }
        }
    }

    private func showUpdateInstallFailure(reason: String) {
        checkUpdateButton.isEnabled = true
        // 动作也要复原，否则按钮写着「检测新版本」却会再次触发安装。
        setVersionAction(installing: false)
        updateStatusLabel?.stringValue = "升级失败：\(reason)"
        updateStatusLabel?.textColor = .systemRed
        ShotLensLogger.event("update_install_failed", level: .error, stage: "update", outcome: "failed")
    }

    private func markUntested() {
        connectionTestTask?.cancel()
        connectionTestTask = nil
        modelFetchTask?.cancel()
        modelFetchTask = nil
        modelArrowButton.isEnabled = true
        setArrowExpanded(false)
        connectionState = .untested
        connectionDetailText = nil
        availableModels = []
        refreshStatus()
    }

    // MARK: - 连接测试

    private var canTestConnection: Bool {
        currentDraftSettings().isLLMConfigured
    }

    private func scheduleConnectionTest() {
        guard canTestConnection else {
            connectionState = .notConfigured
            refreshStatus()
            return
        }
        connectionState = .testing
        refreshStatus()

        connectionTestTask?.cancel()
        connectionTestTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard let self, !Task.isCancelled else { return }
            await MainActor.run { self.testConnection() }
        }
    }

    private func testConnection() {
        syncAPIKeyDraftFromField()
        guard canTestConnection else {
            connectionState = .notConfigured
            refreshStatus()
            return
        }

        let settings = currentDraftSettings()
        connectionTestTask?.cancel()
        connectionTestTask =
        Task { [weak self] in
            guard let self else { return }
            ShotLensLogger.event("api_connection_test_started", stage: "connection_test")
            let report = await LLMConnectionChecker(settings: settings).checkReport()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self.currentDraftSettings() == settings else { return }
                switch report.result {
                case .available:
                    self.connectionState = .available
                    self.connectionDetailText = nil
                case .transientFailure:
                    self.connectionState = .transientFailure
                case .unavailable:
                    self.connectionState = .unavailable
                }
                if let kind = report.failureKind {
                    let failure = PipelineFailurePresentation.make(kind: kind)
                    self.connectionDetailText = "\(failure.title)：\(failure.detail)"
                }
                self.connectionTestTask = nil
                self.refreshStatus()
            }
        }
    }

    // MARK: - 模型列表

    @objc private func modelArrowClicked() {
        // 地址或 Key 为空时给短暂翻转反馈
        guard canTestConnection else {
            connectionState = .notConfigured
            connectionDetailText = "请先填写 API 地址和 Key。"
            refreshStatus()
            return
        }

        setArrowExpanded(true)
        if availableModels.isEmpty {
            fetchModels()
        } else {
            showModelPicker()
            setArrowExpanded(false)
        }
    }

    private func setArrowExpanded(_ expanded: Bool) {
        let symbolName = expanded ? "chevron.up" : "chevron.down"
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        let label = expanded ? "收起模型列表" : "打开模型列表"
        modelArrowButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: label)?.withSymbolConfiguration(config)
        modelArrowButton.toolTip = label
        modelArrowButton.setAccessibilityLabel(label)
    }

    private func fetchModels() {
        guard canTestConnection else { return }

        let settings = currentDraftSettings()
        modelArrowButton.isEnabled = false

        guard let url = settings.modelsURL else {
            modelArrowButton.isEnabled = true
            setArrowExpanded(false)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(settings.effectiveAPIKey)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 8
        let host = url.host?.lowercased() ?? ""
        if host == "api.xiaomimimo.com" || host.hasSuffix(".xiaomimimo.com") {
            request.setValue(settings.effectiveAPIKey, forHTTPHeaderField: "api-key")
        }

        modelFetchTask?.cancel()
        modelFetchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw ModelListFetchError.httpStatus(http.statusCode)
                }
                let modelResponse = try JSONDecoder().decode(ModelListResponse.self, from: data)
                await MainActor.run {
                    guard !Task.isCancelled, self.currentDraftSettings() == settings else { return }
                    self.availableModels = modelResponse.data.map { $0.id }.sorted()
                    self.modelArrowButton.isEnabled = true
                    self.modelFetchTask = nil
                    self.connectionDetailText = self.availableModels.isEmpty
                        ? "服务没有返回可选模型，可以直接手动填写模型名称。"
                        : nil
                    self.refreshStatus()
                    self.showModelPicker()
                    self.setArrowExpanded(false)
                }
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled, self.currentDraftSettings() == settings else { return }
                    self.modelArrowButton.isEnabled = true
                    self.modelFetchTask = nil
                    self.connectionDetailText = self.modelListFailureMessage(for: error)
                    self.refreshStatus()
                    self.setArrowExpanded(false)
                }
            }
        }
    }

    private func showModelPicker() {
        let menu = NSMenu()
        for model in availableModels {
            let item = NSMenuItem(title: model, action: #selector(modelSelected(_:)), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if !availableModels.isEmpty {
            menu.addItem(.separator())
        }
        menu.addItem(NSMenuItem(title: "刷新列表", action: #selector(modelRefreshClicked), keyEquivalent: ""))
        let fieldRect = modelField.convert(modelField.bounds, to: nil)
        let screenRect = window?.convertToScreen(fieldRect) ?? .zero
        menu.popUp(positioning: nil, at: NSPoint(x: screenRect.minX, y: screenRect.minY), in: nil)
    }

    @objc private func modelSelected(_ sender: NSMenuItem) {
        modelField.stringValue = sender.title
        saveSettingsSoon()
    }

    @objc private func modelRefreshClicked() {
        fetchModels()
    }

    private struct ModelListResponse: Decodable {
        let data: [ModelEntry]
        struct ModelEntry: Decodable {
            let id: String
        }
    }

    private func modelListFailureMessage(for error: Error) -> String {
        if let modelError = error as? ModelListFetchError,
           case .httpStatus(let statusCode) = modelError {
            if statusCode == 401 || statusCode == 403 {
                return "模型列表验证失败，请检查 Key 或服务权限。"
            }
            if statusCode == 404 {
                return "服务不提供模型列表，可以直接手动填写模型名称。"
            }
            if statusCode == 429 {
                return "模型列表请求过多，请稍后再试。"
            }
            return "模型列表请求失败（HTTP \(statusCode)）。"
        }
        if let urlError = error as? URLError {
            return urlError.code == .timedOut
                ? "获取模型列表超时，可以直接手动填写模型名称。"
                : "无法连接模型列表，可以直接手动填写模型名称。"
        }
        return "模型列表返回格式无效，可以直接手动填写模型名称。"
    }

    func showPipelineFailure(_ failure: PipelineFailurePresentation) {
        showPipelineMessage(failure.title, detail: failure.detail)
    }

    func showPipelineMessage(_ title: String, detail: String) {
        pipelineMessageTitleLabel?.stringValue = title
        pipelineMessageDetailLabel?.stringValue = detail
        pipelineMessageContainer?.isHidden = false
        updateWindowHeight(animated: true)
    }

    private func hidePipelineMessage() {
        guard pipelineMessageContainer?.isHidden == false else { return }
        pipelineMessageContainer?.isHidden = true
        updateWindowHeight(animated: true)
    }

    @objc private func settingsDidChange() {
        refreshStatus()
    }

    @objc private func shortcutDidChange() {}

    @objc private func appDidBecomeActive() {
        refreshStatus()
        performAutomaticUpdateCheckIfNeeded()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField {
            if field === apiKeyField {
                // 明文编辑时直接写入，密文时忽略（显示的是圆点不是真实值）
                syncAPIKeyDraftFromField()
            }

            if field === apiEndpointField || field === apiKeyField || field === modelField {
                markUntested()
            }
        }
        saveSettingsSoon()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if obj.object as? NSTextField === apiKeyField {
            // 失焦前最后一次同步，防止极端情况下 apiKeyValue 未更新
            if isApiKeyVisible {
                apiKeyValue = apiKeyField.stringValue
            }
            if apiKeyAutoRevealed {
                apiKeyAutoRevealed = false
                isApiKeyVisible = false
                updateApiKeyDisplay()
                updateApiKeyEyeIcon()
            }
        }
        pendingSave?.cancel()
        if !currentDraftSettings().save() {
            showPipelineMessage("无法保存 API Key", detail: "钥匙串写入失败，原有 Key 未被覆盖。")
        }
        refreshStatus()
    }

    private func syncAPIKeyDraftFromField() {
        guard isApiKeyVisible else { return }
        apiKeyValue = apiKeyField.stringValue
    }
}

private enum ModelListFetchError: Error, ShotLensDiagnosticError {
    case httpStatus(Int)

    var diagnosticCode: String { "models.http_error" }

    var diagnosticMetadata: [String: String] {
        switch self {
        case .httpStatus(let statusCode):
            return ["http_status": String(statusCode)]
        }
    }
}

private final class SettingsCardStackView: NSStackView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBackground()
    }

    func updateBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let tint: NSColor = isDark ? .white : .black
        layer?.backgroundColor = tint.withAlphaComponent(SettingsStyle.cardOpacity).cgColor
    }
}

private final class SettingsDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsSwitchControl: NSControl {
    var onChange: (() -> Void)?

    var isOn = false {
        didSet { needsDisplay = true }
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: SettingsStyle.switchWidth, height: SettingsStyle.rowHeight)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func draw(_ dirtyRect: NSRect) {
        let trackRect = bounds.insetBy(dx: 0, dy: (bounds.height - SettingsStyle.switchHeight) / 2)
        let trackColor = isOn
            ? NSColor.controlAccentColor
            : NSColor.labelColor.withAlphaComponent(SettingsStyle.switchOffOpacity)
        trackColor.setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: trackRect.height / 2, yRadius: trackRect.height / 2).fill()

        let thumbSize = SettingsStyle.switchThumbSize
        let offset = isOn ? SettingsStyle.switchThumbOffset : -SettingsStyle.switchThumbOffset
        let thumbRect = NSRect(
            x: bounds.midX + offset - thumbSize / 2,
            y: bounds.midY - thumbSize / 2,
            width: thumbSize,
            height: thumbSize
        )
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(SettingsStyle.switchThumbShadowOpacity)
        shadow.shadowBlurRadius = SettingsStyle.switchThumbShadowRadius
        shadow.shadowOffset = NSSize(width: 0, height: -SettingsStyle.switchThumbShadowOffset)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: thumbRect).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        isOn.toggle()
        onChange?()
    }
}

private final class ShotLensGlyphIconView: NSView {
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let side = min(bounds.width, bounds.height)
        let rect = NSRect(
            x: bounds.midX - side / 2,
            y: bounds.midY - side / 2,
            width: side,
            height: side
        )

        NSColor(calibratedRed: 0.035, green: 0.039, blue: 0.044, alpha: 1).setFill()
        NSBezierPath(roundedRect: rect, xRadius: side * 0.25, yRadius: side * 0.25).fill()

        let text = "译" as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: side * 0.48, weight: .black),
            .foregroundColor: NSColor.white
        ]
        let textSize = text.size(withAttributes: attributes)
        let textRect = NSRect(
            x: rect.midX - textSize.width / 2,
            y: rect.midY - textSize.height / 2 + side * 0.02,
            width: textSize.width,
            height: textSize.height
        )
        text.draw(in: textRect, withAttributes: attributes)
    }
}
