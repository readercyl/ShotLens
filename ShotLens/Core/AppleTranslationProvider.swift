import AppKit
import Foundation
import NaturalLanguage
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// 本地离线翻译状态（用于设置页展示与主链路快速决策）。
enum AppleTranslationPackState: Equatable, Sendable {
    case unsupportedOS
    case notInstalled
    case installed
    case downloading
}

/// 基于 Apple 原生 `Translation.framework` 的端侧离线翻译引擎。
/// - 编译目标保持 macOS 14.0，框架自动弱链接，不会影响 macOS 14 老用户启动。
/// - macOS 26.0+ 无界面直调 `TranslationSession(installedSource:target:)`（按 actor 串行保护非 Sendable 会话），
///   macOS 26.4+ 启用 `.lowLatency` 与 `skipsTranslation`。
/// - macOS 15.0–25.x 通过带取消/超时/单次恢复护栏的隐藏 `.translationTask` 桥接执行。
/// - 未安装语言包或不支持语种时返回空/局部结果，由主链路自动无缝回退云端流式 LLM。
final class AppleTranslationEngine: @unchecked Sendable {
    static let shared = AppleTranslationEngine()

    static let offlineAccelerationEnabledKey = "ShotLens_OfflineAccelerationEnabled"
    static let didChangeAvailabilityNotification = Notification.Name("ShotLensAppleTranslationAvailabilityDidChange")

    /// 默认开启离线加速（仅在系统支持且离线语言包已就绪时生效，未安装时静默回退云端）。
    static var isOfflineAccelerationEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: offlineAccelerationEnabledKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: offlineAccelerationEnabledKey)
            NotificationCenter.default.post(name: didChangeAvailabilityNotification, object: nil)
        }
    }

    static var isPlatformSupported: Bool {
        #if canImport(Translation)
        if #available(macOS 15.0, *) {
            return true
        }
        #endif
        return false
    }

    private let lock = NSLock()
    /// 缓存已安装到简体中文的源语言代码（如 "en", "ja", "ko"），避免主热路径重复 IPC 查询。
    private var installedSourcesToZhHans = Set<String>()
    private var hasCheckedAvailability = false
    /// 每个语种对应一个串行化的热态会话容器，防止并发访问非 Sendable 的 `TranslationSession`。
    private var cachedSessions: [String: AnyObject] = [:]

    private static let candidateSources = [
        "en", "ja", "ko", "fr", "de", "es", "pt", "ru", "it", "nl", "pl", "vi", "id", "th", "tr", "uk", "ar", "hi"
    ]

    private init() {}

    /// 同步快速判断当前是否有任一常用离线包已就绪（供主流程零延迟预检）。
    var hasAnyInstalledPackCached: Bool {
        lock.withLock { !installedSourcesToZhHans.isEmpty }
    }

    var isEnglishInstalledCached: Bool {
        lock.withLock { installedSourcesToZhHans.contains("en") }
    }

    var hasCheckedAvailabilityCached: Bool {
        lock.withLock { hasCheckedAvailability }
    }

    func cachedInstalledSources() -> Set<String> {
        lock.withLock { installedSourcesToZhHans }
    }

    private func updateInstalledSources(_ installed: Set<String>) -> (changed: Bool, shouldPrewarmEn: Bool) {
        lock.withLock {
            let changed = installed != installedSourcesToZhHans || !hasCheckedAvailability
            installedSourcesToZhHans = installed
            hasCheckedAvailability = true
            let shouldPrewarmEn = installed.contains("en") && Self.isOfflineAccelerationEnabled
            return (changed, shouldPrewarmEn)
        }
    }

    private func removeCachedSession(forKey key: String) {
        lock.withLock {
            _ = cachedSessions.removeValue(forKey: key)
        }
    }

    /// 若尚未完成可用性检查（例如冷启动刚按热键且未配置 API），按需等待一次查询完成。
    @discardableResult
    func ensureAvailabilityChecked() async -> Bool {
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return false }
        if hasCheckedAvailabilityCached {
            return hasAnyInstalledPackCached
        }
        let installed = await queryInstalledSourcesToZhHans()
        let state = updateInstalledSources(installed)
        if state.changed {
            await MainActor.run {
                NotificationCenter.default.post(name: Self.didChangeAvailabilityNotification, object: nil)
            }
        }
        return !installed.isEmpty
        #else
        return false
        #endif
    }

    /// 启动时后台刷新离线语言包可用性；若英文包已安装，立即在串行会话上预热 ANE 模型。
    func refreshAvailabilityAndPrewarm() {
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return }
        Task.detached(priority: .utility) { [self] in
            let installed = await queryInstalledSourcesToZhHans()
            let state = updateInstalledSources(installed)

            if state.changed {
                await MainActor.run {
                    NotificationCenter.default.post(name: Self.didChangeAvailabilityNotification, object: nil)
                }
            }

            if state.shouldPrewarmEn {
                await prewarmSession(sourceIdentifier: "en")
            }
        }
        #endif
    }

    /// 实时查询英文 -> 简体中文离线包状态（供设置页刷新）。
    func queryEnglishPackState() async -> AppleTranslationPackState {
        #if canImport(Translation)
        guard #available(macOS 15.0, *) else { return .unsupportedOS }
        let installed = await queryInstalledSourcesToZhHans()
        _ = updateInstalledSources(installed)
        return installed.contains("en") ? .installed : .notInstalled
        #else
        return .unsupportedOS
        #endif
    }

    /// 尝试使用本机已安装的 Apple 离线语言包极速翻译所有支持的块。
    /// - Returns: 与 `texts` 等长的数组；不支持或未安装语言包的块为 `nil`（可交给云端补译）。
    ///            如果全部块都无法离线翻译，返回 `nil`。
    func translateAvailable(
        _ texts: [String],
        to targetLanguage: String = "zh-Hans",
        onProgress: TranslationProgressHandler? = nil
    ) async -> TranslationBatchResult? {
        #if canImport(Translation)
        guard Self.isOfflineAccelerationEnabled, !texts.isEmpty else { return nil }
        guard #available(macOS 15.0, *) else { return nil }

        var installed = cachedInstalledSources()
        if !hasCheckedAvailabilityCached {
            installed = await queryInstalledSourcesToZhHans()
            _ = updateInstalledSources(installed)
        }
        guard !installed.isEmpty else { return nil }

        var results = [String?](repeating: nil, count: texts.count)
        var buckets: [String: [(index: Int, text: String)]] = [:]
        var passthroughCount = 0

        for (index, rawText) in texts.enumerated() {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || shouldKeepUntranslatedLocally(trimmed) {
                results[index] = rawText
                passthroughCount += 1
                continue
            }
            guard let sourceLang = detectSourceLanguage(for: trimmed),
                  installed.contains(sourceLang) else {
                continue
            }
            buckets[sourceLang, default: []].append((index: index, text: trimmed))
        }

        guard !buckets.isEmpty else {
            if passthroughCount == texts.count {
                return TranslationBatchResult(translations: results)
            }
            return nil
        }

        let targetLocale = Locale.Language(identifier: targetLanguage)
        var translatedAny = false

        for (sourceLang, items) in buckets {
            if Task.isCancelled { return nil }
            let translatedMap: [Int: String]
            if #available(macOS 26.0, *) {
                translatedMap = await translateBucketMacOS26(
                    items: items,
                    sourceIdentifier: sourceLang,
                    target: targetLocale,
                    totalCount: texts.count,
                    currentResults: results,
                    onProgress: onProgress
                )
            } else {
                translatedMap = await translateBucketMacOS15(
                    items: items,
                    sourceIdentifier: sourceLang,
                    target: targetLocale
                )
            }
            for (idx, value) in translatedMap {
                results[idx] = value
                translatedAny = true
            }
        }

        guard translatedAny || passthroughCount > 0 else { return nil }
        return TranslationBatchResult(translations: results)
        #else
        return nil
        #endif
    }

    #if canImport(Translation)
    @available(macOS 15.0, *)
    private func queryInstalledSourcesToZhHans() async -> Set<String> {
        let availability = LanguageAvailability()
        let target = Locale.Language(identifier: "zh-Hans")
        // 先检查最常用的 en/ja/ko，再检查其余语言。
        var installed = Set<String>()
        for code in Self.candidateSources {
            let status = await availability.status(from: Locale.Language(identifier: code), to: target)
            if status == .installed {
                installed.insert(code)
            }
        }
        return installed
    }

    @available(macOS 15.0, *)
    private func prewarmSession(sourceIdentifier: String) async {
        guard #available(macOS 26.0, *) else { return }
        let actorSession = obtainSessionMacOS26(
            sourceIdentifier: sourceIdentifier,
            target: Locale.Language(identifier: "zh-Hans")
        )
        await actorSession.prewarm()
    }

    @available(macOS 26.0, *)
    private func obtainSessionMacOS26(
        sourceIdentifier: String,
        target: Locale.Language
    ) -> SerializedAppleTranslationSession {
        let key = "\(sourceIdentifier)->\(target.minimalIdentifier)"
        return lock.withLock {
            if let existing = cachedSessions[key] as? SerializedAppleTranslationSession {
                return existing
            }
            let created = SerializedAppleTranslationSession(
                sourceIdentifier: sourceIdentifier,
                target: target
            )
            cachedSessions[key] = created
            return created
        }
    }

    @available(macOS 26.0, *)
    private func translateBucketMacOS26(
        items: [(index: Int, text: String)],
        sourceIdentifier: String,
        target: Locale.Language,
        totalCount: Int,
        currentResults: [String?],
        onProgress: TranslationProgressHandler?
    ) async -> [Int: String] {
        let actorSession = obtainSessionMacOS26(sourceIdentifier: sourceIdentifier, target: target)
        do {
            return try await actorSession.translate(
                items: items,
                sourceIdentifier: sourceIdentifier,
                totalCount: totalCount,
                currentResults: currentResults,
                onProgress: onProgress
            )
        } catch is CancellationError {
            return [:]
        } catch {
            let key = "\(sourceIdentifier)->\(target.minimalIdentifier)"
            removeCachedSession(forKey: key)
            ShotLensLogger.event(
                "apple_translation_failed",
                level: .warning,
                stage: "translation",
                outcome: "fallback",
                error: error
            )
            return [:]
        }
    }

    /// macOS 15.0–25.x 兼容路径：通过带超时、取消与 requestID 隔离的隐藏 `.translationTask` 桥接器执行。
    @available(macOS 15.0, *)
    private func translateBucketMacOS15(
        items: [(index: Int, text: String)],
        sourceIdentifier: String,
        target: Locale.Language
    ) async -> [Int: String] {
        await MacOS15TranslationBridge.shared.translate(
            items: items,
            source: Locale.Language(identifier: sourceIdentifier),
            target: target
        )
    }

    /// 在 macOS 26.4+ 中为 URL、反引号代码和已有中文标注 `skipsTranslation`，
    /// 让 Apple 离线引擎原生保留这些受保护片段。
    @available(macOS 26.4, *)
    fileprivate static func makeProtectedAttributedString(_ text: String, sourceIdentifier: String) -> AttributedString {
        var attributed = AttributedString(text)
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        var patterns = [
            #"`[^`\n]+`"#,
            #"(?:https?://|www\.)[^\s<>]+"#
        ]
        if sourceIdentifier != "ja" {
            patterns.append(#"\p{Han}+"#)
        }

        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            for match in regex.matches(in: text, range: fullRange) {
                guard let stringRange = Range(match.range, in: text),
                      let attrLower = AttributedString.Index(stringRange.lowerBound, within: attributed),
                      let attrUpper = AttributedString.Index(stringRange.upperBound, within: attributed) else {
                    continue
                }
                attributed[attrLower..<attrUpper].translation.skipsTranslation = true
            }
        }
        return attributed
    }
    #endif

    // MARK: - 极速语种检测与无需翻译过滤

    func shouldKeepUntranslatedLocally(_ text: String) -> Bool {
        // 纯中文（不含假名、不含拉丁/其他外语字母）或纯数字/符号直接原样保留。
        let hasNonHanLetter = text.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar)
                && !((0x3400...0x4DBF).contains(scalar.value)
                    || (0x4E00...0x9FFF).contains(scalar.value)
                    || (0xF900...0xFAFF).contains(scalar.value))
        }
        if !hasNonHanLetter {
            return true
        }
        // 纯 URL 直接保留。
        if text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("www."),
           !text.contains(where: \.isWhitespace) {
            return true
        }
        return false
    }

    func detectSourceLanguage(for text: String) -> String? {
        // 1. 强非拉丁脚本特征（零误判、微秒级）
        let scalars = text.unicodeScalars
        if scalars.contains(where: { (0x3040...0x30FF).contains($0.value) || (0x31F0...0x31FF).contains($0.value) }) {
            return "ja"
        }
        if scalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value) }) {
            return "ko"
        }
        if scalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            return "ru"
        }
        if scalars.contains(where: { (0x0600...0x06FF).contains($0.value) }) {
            return "ar"
        }
        if scalars.contains(where: { (0x0E00...0x0E7F).contains($0.value) }) {
            return "th"
        }
        if scalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
            return "hi"
        }
        if scalars.contains(where: { (0x1E00...0x1EFF).contains($0.value) }) {
            return "vi"
        }
        // 希腊文、希伯来文等不支持离线直翻或易误判为英语的脚本直接交由 NLLanguageRecognizer / 云端处理。
        let hasOtherNonLatinLetter = scalars.contains { scalar in
            guard CharacterSet.letters.contains(scalar) else { return false }
            let v = scalar.value
            let isHan = (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            let isLatin = (65...90).contains(v) || (97...122).contains(v) || (0x00C0...0x024F).contains(v)
            return !isHan && !isLatin
        }
        if hasOtherNonLatinLetter {
            return nil
        }

        // 2. 去掉中文汉字后用 NLLanguageRecognizer 识别拉丁语系（防止中英混排被判成 zh-Hans）
        let foreignPart = String(scalars.filter { scalar in
            !((0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value))
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        guard !foreignPart.isEmpty else { return nil }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(foreignPart)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        let best = hypotheses.max(by: { $0.value < $1.value })

        let isPureASCIILatin = !foreignPart.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) && !((65...90).contains(scalar.value) || (97...122).contains(scalar.value))
        }

        if let best, let mapped = mapNLLanguage(best.key) {
            // 高置信度直接采用（避免把德语 "Einstellungen"、西班牙语 "Guardar" 等错路由到英文包）。
            if best.value >= 0.65 {
                return mapped
            }
            // 中等置信度且包含非 ASCII 拉丁变音符（如法/德/西/葡），采用识别结果。
            if !isPureASCIILatin && best.value >= 0.45 {
                return mapped
            }
        }

        // 仅对纯 ASCII 短 UI 词条（如 "Settings", "Copy", "Cancel"）在低置信时按英文兜底；
        // 非纯 ASCII 或无法映射语种返回 nil，由云端大模型处理而非强行送进英文包。
        if isPureASCIILatin {
            return "en"
        }
        return nil
    }

    private func mapNLLanguage(_ language: NLLanguage) -> String? {
        switch language {
        case .english: return "en"
        case .japanese: return "ja"
        case .korean: return "ko"
        case .french: return "fr"
        case .german: return "de"
        case .spanish: return "es"
        case .portuguese: return "pt"
        case .russian: return "ru"
        case .italian: return "it"
        case .dutch: return "nl"
        case .polish: return "pl"
        case .vietnamese: return "vi"
        case .indonesian: return "id"
        case .thai: return "th"
        case .turkish: return "tr"
        case .ukrainian: return "uk"
        case .arabic: return "ar"
        case .hindi: return "hi"
        default: return nil
        }
    }
}

#if canImport(Translation)
/// 按非重入 FIFO 队列串行保护每个非 Sendable 的 `TranslationSession`，
/// 防止 Swift actor 在 `await` 挂起点重入导致预热与真实截图并发访问同一会话实例。
@available(macOS 26.0, *)
private actor SerializedAppleTranslationSession {
    private let sourceIdentifier: String
    private let target: Locale.Language
    private var session: TranslationSession
    private var isBusy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(sourceIdentifier: String, target: Locale.Language) {
        self.sourceIdentifier = sourceIdentifier
        self.target = target
        self.session = Self.makeSession(sourceIdentifier: sourceIdentifier, target: target)
    }

    private static func makeSession(sourceIdentifier: String, target: Locale.Language) -> TranslationSession {
        let source = Locale.Language(identifier: sourceIdentifier)
        if #available(macOS 26.4, *) {
            return TranslationSession(
                installedSource: source,
                target: target,
                preferredStrategy: .lowLatency
            )
        } else {
            return TranslationSession(installedSource: source, target: target)
        }
    }

    private func acquireTurn() async {
        if !isBusy {
            isBusy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseTurn() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isBusy = false
        }
    }

    private func resetSession() {
        session.cancel()
        session = Self.makeSession(sourceIdentifier: sourceIdentifier, target: target)
    }

    func prewarm() async {
        await acquireTurn()
        defer { releaseTurn() }
        _ = try? await session.translate("Hello")
    }

    func translate(
        items: [(index: Int, text: String)],
        sourceIdentifier: String,
        totalCount: Int,
        currentResults: [String?],
        onProgress: TranslationProgressHandler?
    ) async throws -> [Int: String] {
        await acquireTurn()
        defer { releaseTurn() }
        try Task.checkCancellation()

        let requests: [TranslationSession.Request] = items.map { item in
            if #available(macOS 26.4, *) {
                let attributed = AppleTranslationEngine.makeProtectedAttributedString(
                    item.text,
                    sourceIdentifier: sourceIdentifier
                )
                return TranslationSession.Request(
                    sourceText: attributed,
                    clientIdentifier: String(item.index)
                )
            } else {
                return TranslationSession.Request(
                    sourceText: item.text,
                    clientIdentifier: String(item.index)
                )
            }
        }

        var output: [Int: String] = [:]
        var progressive = currentResults

        if items.count <= 3 {
            let responses = try await session.translations(from: requests)
            if Task.isCancelled {
                resetSession()
                throw CancellationError()
            }
            for response in responses {
                if let idStr = response.clientIdentifier, let idx = Int(idStr) {
                    let text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        output[idx] = text
                    }
                }
            }
            return output
        }

        var lastProgressAt = ProcessInfo.processInfo.systemUptime
        for try await response in session.translate(batch: requests) {
            if Task.isCancelled {
                // 当前调用独占会话令牌：取消并重建干净会话，绝不误伤后续排队调用。
                resetSession()
                throw CancellationError()
            }
            if let idStr = response.clientIdentifier, let idx = Int(idStr) {
                let text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    output[idx] = text
                    progressive[idx] = text
                    let now = ProcessInfo.processInfo.systemUptime
                    let completed = progressive.compactMap { $0 }.count
                    if completed < totalCount && (now - lastProgressAt >= 0.035 || completed == 1) {
                        lastProgressAt = now
                        await onProgress?(TranslationBatchResult(translations: progressive))
                    }
                }
            }
        }
        return output
    }
}

/// 设置页触发系统原生离线翻译语言包下载的轻量 SwiftUI 桥接器。
/// 挂载在普通的容器视图（如 `settingsDocument`）中，不直接插入 `NSScrollView` 内部层级。
@available(macOS 15.0, *)
@MainActor
final class AppleTranslationDownloadPresenter {
    private var hostingView: NSHostingView<DownloadTriggerView>?
    private let state = DownloadTriggerState()
    private var storedConfig: TranslationSession.Configuration?

    func requestDownload(
        sourceIdentifier: String = "en",
        targetIdentifier: String = "zh-Hans",
        in containerView: NSView,
        onFinished: @escaping @MainActor (Bool) -> Void
    ) {
        if hostingView == nil {
            let view = NSHostingView(rootView: DownloadTriggerView(state: state))
            view.frame = NSRect(x: 0, y: 0, width: 1, height: 1)
            view.alphaValue = 0
            containerView.addSubview(view)
            hostingView = view
        }

        let requestID = UUID()
        state.activeRequestID = requestID
        state.onFinished = { [weak self] finishedID, success in
            guard let self, self.state.activeRequestID == finishedID else { return }
            self.state.activeRequestID = nil
            if success {
                AppleTranslationEngine.shared.refreshAvailabilityAndPrewarm()
            }
            onFinished(success)
        }

        // 复用并原地 invalidate 已有 Configuration，确保 version 严格递增（1 -> 2 -> 3...），
        // 避免新构造 Configuration.invalidate() 恒为 version == 1 导致 SwiftUI 判等跳过触发。
        var config = storedConfig ?? TranslationSession.Configuration(
            source: Locale.Language(identifier: sourceIdentifier),
            target: Locale.Language(identifier: targetIdentifier)
        )
        config.invalidate()
        storedConfig = config

        DispatchQueue.main.async { [weak self] in
            guard let self, self.state.activeRequestID == requestID else { return }
            self.state.configuration = config
        }
    }

    func cancelPending() {
        state.activeRequestID = nil
        state.onFinished = nil
    }

    @MainActor
    private final class DownloadTriggerState: ObservableObject {
        @Published var configuration: TranslationSession.Configuration?
        var activeRequestID: UUID?
        var onFinished: (@MainActor (UUID, Bool) -> Void)?
    }

    private struct DownloadTriggerView: View {
        @ObservedObject var state: DownloadTriggerState

        var body: some View {
            Color.clear
                .frame(width: 1, height: 1)
                .translationTask(state.configuration) { session in
                    let requestID = await MainActor.run { state.activeRequestID }
                    guard let requestID else { return }
                    do {
                        try await session.prepareTranslation()
                        await MainActor.run {
                            state.onFinished?(requestID, true)
                        }
                    } catch {
                        await MainActor.run {
                            state.onFinished?(requestID, false)
                        }
                    }
                }
        }
    }
}

/// macOS 15.0–25.x 兼容桥接器：单次恢复护栏 + 请求 ID 隔离 + 超时取消，
/// 杜绝 continuation 泄漏、跨请求劫持或离线包失效时的无限挂起。
@available(macOS 15.0, *)
@MainActor
private final class MacOS15TranslationBridge {
    static let shared = MacOS15TranslationBridge()

    private var hostWindow: NSWindow?
    private let state = BridgeState()
    private var storedConfigs: [String: TranslationSession.Configuration] = [:]

    func translate(
        items: [(index: Int, text: String)],
        source: Locale.Language,
        target: Locale.Language
    ) async -> [Int: String] {
        // 若已有前一次请求挂起，先安全以空结果收尾，防止 continuation 泄漏。
        state.failActiveRequest()
        ensureHostWindow()

        let requestID = UUID()
        let resumeBox = BridgeResumeBox()
        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            if self?.state.activeRequestID == requestID {
                self?.state.failActiveRequest()
            }
            resumeBox.resume(with: [:])
        }

        let result = await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { (continuation: CheckedContinuation<[Int: String], Never>) in
                resumeBox.install(continuation: continuation)
                state.activeRequestID = requestID
                state.pendingWork = { session in
                    var map: [Int: String] = [:]
                    let requests = items.map {
                        TranslationSession.Request(sourceText: $0.text, clientIdentifier: String($0.index))
                    }
                    let responses = try await session.translations(from: requests)
                    for response in responses {
                        if let idStr = response.clientIdentifier, let idx = Int(idStr) {
                            let text = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !text.isEmpty {
                                map[idx] = text
                            }
                        }
                    }
                    return map
                }
                state.resumeBox = resumeBox

                let key = "\(source.minimalIdentifier)->\(target.minimalIdentifier)"
                var config = storedConfigs[key] ?? TranslationSession.Configuration(source: source, target: target)
                config.invalidate()
                storedConfigs[key] = config
                state.configuration = config
            }
        }, onCancel: {
            Task { @MainActor [weak self] in
                if self?.state.activeRequestID == requestID {
                    self?.state.failActiveRequest()
                }
                resumeBox.resume(with: [:])
            }
        })

        timeoutTask.cancel()
        return result
    }

    private func ensureHostWindow() {
        guard hostWindow == nil else { return }
        let window = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: 2, height: 2),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BridgeView(state: state))
        window.orderBack(nil)
        hostWindow = window
    }

    private final class BridgeResumeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<[Int: String], Never>?
        private var resumed = false
        private var earlyValue: [Int: String]?

        func install(continuation: CheckedContinuation<[Int: String], Never>) {
            lock.withLock {
                if let early = earlyValue {
                    resumed = true
                    continuation.resume(returning: early)
                } else {
                    self.continuation = continuation
                }
            }
        }

        func resume(with value: [Int: String]) {
            let cont: CheckedContinuation<[Int: String], Never>? = lock.withLock {
                guard !resumed else { return nil }
                resumed = true
                if let c = continuation {
                    continuation = nil
                    return c
                }
                earlyValue = value
                return nil
            }
            cont?.resume(returning: value)
        }
    }

    @MainActor
    private final class BridgeState: ObservableObject {
        @Published var configuration: TranslationSession.Configuration?
        var activeRequestID: UUID?
        var pendingWork: ((TranslationSession) async throws -> [Int: String])?
        var resumeBox: BridgeResumeBox?

        func failActiveRequest() {
            let box = resumeBox
            activeRequestID = nil
            pendingWork = nil
            resumeBox = nil
            box?.resume(with: [:])
        }
    }

    private struct BridgeView: View {
        @ObservedObject var state: BridgeState

        var body: some View {
            Color.clear
                .frame(width: 2, height: 2)
                .translationTask(state.configuration) { session in
                    let captured: (UUID, (TranslationSession) async throws -> [Int: String], BridgeResumeBox)? = await MainActor.run {
                        guard let id = state.activeRequestID,
                              let work = state.pendingWork,
                              let box = state.resumeBox else { return nil }
                        state.pendingWork = nil
                        return (id, work, box)
                    }
                    guard let (requestID, work, box) = captured else { return }
                    let result = (try? await work(session)) ?? [:]
                    await MainActor.run {
                        if state.activeRequestID == requestID {
                            state.activeRequestID = nil
                            state.resumeBox = nil
                        }
                        box.resume(with: result)
                    }
                }
        }
    }
}
#endif
