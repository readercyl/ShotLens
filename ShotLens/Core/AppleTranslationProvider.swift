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

/// 本地离线翻译结果及缓存命中明细（用于遥测与零延迟预翻译验收）。
struct AppleTranslationDetailedResult: Sendable {
    let batch: TranslationBatchResult
    let cacheHitCount: Int
    let translatedCount: Int
    let passthroughCount: Int
}

/// 纯内存有界 LRU 翻译缓存（绝不落盘、退进程即清），供拖拽期端侧预翻译与连续截图零延迟复用。
private final class AppleTranslationMemoryCache: @unchecked Sendable {
    private let lock = NSLock()
    private let maxEntries: Int
    private var values: [String: String] = [:]
    private var order: [String] = []

    init(maxEntries: Int = 192) {
        self.maxEntries = max(16, maxEntries)
    }

    func value(forKey key: String) -> String? {
        lock.withLock {
            guard let found = values[key] else { return nil }
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
            order.append(key)
            return found
        }
    }

    func store(_ value: String, forKey key: String) {
        lock.withLock {
            values[key] = value
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
            order.append(key)
            while order.count > maxEntries {
                let oldest = order.removeFirst()
                values.removeValue(forKey: oldest)
            }
        }
    }

    func clear() {
        lock.withLock {
            values.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
        }
    }
}

/// 基于 Apple 原生 `Translation.framework` 的端侧离线翻译引擎。
/// - 编译目标保持 macOS 14.0，框架自动弱链接，不会影响 macOS 14 老用户启动。
/// - macOS 26.0+ 无界面直调 `TranslationSession(installedSource:target:)`（按 actor 串行保护非 Sendable 会话），
///   macOS 26.4+ 启用 `.lowLatency` 与 `skipsTranslation`。
/// - macOS 15.0–25.x 通过带取消/超时/单次恢复护栏的隐藏 `.translationTask` 桥接执行。
/// - 离线可用时优先直出，并支持拖拽期纯本地投机预翻译与进程内 LRU 缓存复用。
final class AppleTranslationEngine: @unchecked Sendable {
    static let shared = AppleTranslationEngine()

    static let offlineAccelerationEnabledKey = "ShotLens_OfflineAccelerationEnabled"
    private static let installedSourcesCacheKey = "ShotLens_OfflineInstalledSourcesCache"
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
    /// 纯内存端侧译文缓存，支撑拖拽期预翻译命中与连续截图复用。
    private let memoryCache = AppleTranslationMemoryCache(maxEntries: 192)

    private static let candidateSources = [
        "en", "ja", "ko", "fr", "de", "es", "pt", "ru", "it", "nl", "pl", "vi", "id", "th", "tr", "uk", "ar", "hi"
    ]
    private static let candidateSourceSet = Set(candidateSources)

    private init() {
        if Self.isPlatformSupported,
           let saved = UserDefaults.standard.stringArray(forKey: Self.installedSourcesCacheKey) {
            let valid = Set(saved.filter { Self.candidateSourceSet.contains($0) })
            if !valid.isEmpty {
                installedSourcesToZhHans = valid
            }
        }
    }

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

    func clearTranslationCacheForTesting() {
        memoryCache.clear()
    }

    private static func cacheKey(sourceLang: String, targetLanguage: String, text: String) -> String {
        "\(sourceLang)->\(targetLanguage)::\(text)"
    }

    private func updateInstalledSources(_ installed: Set<String>) -> (changed: Bool, shouldPrewarmEn: Bool) {
        let sorted = installed.sorted()
        UserDefaults.standard.set(sorted, forKey: Self.installedSourcesCacheKey)
        return lock.withLock {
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
        await translateAvailableDetailed(texts, to: targetLanguage, onProgress: onProgress)?.batch
    }

    /// 带缓存命中与端侧翻译统计的完整离线翻译入口。
    func translateAvailableDetailed(
        _ texts: [String],
        to targetLanguage: String = "zh-Hans",
        onProgress: TranslationProgressHandler? = nil
    ) async -> AppleTranslationDetailedResult? {
        #if canImport(Translation)
        guard Self.isOfflineAccelerationEnabled, !texts.isEmpty else { return nil }
        guard #available(macOS 15.0, *) else { return nil }

        var installed = cachedInstalledSources()
        if installed.isEmpty, !hasCheckedAvailabilityCached {
            installed = await queryInstalledSourcesToZhHans()
            _ = updateInstalledSources(installed)
        }
        guard !installed.isEmpty else { return nil }

        let resolvedLanguages = resolveSourceLanguages(for: texts, installed: installed)
        var results = [String?](repeating: nil, count: texts.count)
        var buckets: [String: [(index: Int, text: String)]] = [:]
        var passthroughCount = 0
        var cacheHitCount = 0

        for (index, rawText) in texts.enumerated() {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || shouldKeepUntranslatedLocally(trimmed) {
                results[index] = rawText
                passthroughCount += 1
                continue
            }
            guard let sourceLang = resolvedLanguages[index],
                  installed.contains(sourceLang) else {
                continue
            }
            let key = Self.cacheKey(sourceLang: sourceLang, targetLanguage: targetLanguage, text: trimmed)
            if let cached = memoryCache.value(forKey: key) {
                results[index] = cached
                cacheHitCount += 1
                continue
            }
            buckets[sourceLang, default: []].append((index: index, text: trimmed))
        }

        if buckets.isEmpty {
            guard cacheHitCount > 0 || passthroughCount == texts.count else { return nil }
            return AppleTranslationDetailedResult(
                batch: TranslationBatchResult(translations: results),
                cacheHitCount: cacheHitCount,
                translatedCount: 0,
                passthroughCount: passthroughCount
            )
        }

        // 若部分块已命中预翻译缓存，立即在 0 ms 推送首帧渐进结果，再补齐剩余未缓存块。
        let preCompleted = results.compactMap { $0 }.count
        if cacheHitCount > 0, preCompleted > 0, preCompleted < texts.count {
            await onProgress?(TranslationBatchResult(translations: results))
        }

        let targetLocale = Locale.Language(identifier: targetLanguage)
        var translatedCount = 0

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
            for item in items {
                if let value = translatedMap[item.index] {
                    results[item.index] = value
                    translatedCount += 1
                    let key = Self.cacheKey(sourceLang: sourceLang, targetLanguage: targetLanguage, text: item.text)
                    memoryCache.store(value, forKey: key)
                }
            }
        }

        guard translatedCount > 0 || cacheHitCount > 0 else { return nil }
        return AppleTranslationDetailedResult(
            batch: TranslationBatchResult(translations: results),
            cacheHitCount: cacheHitCount,
            translatedCount: translatedCount,
            passthroughCount: passthroughCount
        )
        #else
        return nil
        #endif
    }

    /// 拖拽框选期纯本地微批预翻译：逐条提交到已预热的 Apple ANE 会话并写入纯内存 LRU 缓存。
    /// - Note: 每条检查 `shouldContinue()` 与 `Task.isCancelled`，松手瞬间立刻让出，绝不阻塞主流程，也不拆毁热态会话。
    @discardableResult
    func pretranslateSpeculatively(
        _ texts: [String],
        to targetLanguage: String = "zh-Hans",
        shouldContinue: @escaping @Sendable () -> Bool
    ) async -> Int {
        #if canImport(Translation)
        guard Self.isOfflineAccelerationEnabled, !texts.isEmpty, shouldContinue() else { return 0 }
        guard #available(macOS 26.0, *) else { return 0 }

        let installed = cachedInstalledSources()
        guard !installed.isEmpty else { return 0 }

        let resolvedLanguages = resolveSourceLanguages(for: texts, installed: installed)
        let targetLocale = Locale.Language(identifier: targetLanguage)
        var newlyCached = 0

        for (index, rawText) in texts.enumerated() {
            if Task.isCancelled || !shouldContinue() { break }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !shouldKeepUntranslatedLocally(trimmed),
                  let sourceLang = resolvedLanguages[index],
                  installed.contains(sourceLang) else {
                continue
            }
            let key = Self.cacheKey(sourceLang: sourceLang, targetLanguage: targetLanguage, text: trimmed)
            if memoryCache.value(forKey: key) != nil {
                continue
            }
            let actorSession = obtainSessionMacOS26(sourceIdentifier: sourceLang, target: targetLocale)
            switch await actorSession.translateSingleSpeculative(
                text: trimmed,
                sourceIdentifier: sourceLang,
                shouldContinue: shouldContinue
            ) {
            case .translated(let translated):
                memoryCache.store(translated, forKey: key)
                newlyCached += 1
            case .stopped:
                return newlyCached
            case .failed:
                // 真实执行失败（例如语言包在系统设置中被卸载或翻译守护异常）：立即终止预翻译循环并后台自愈。
                refreshAvailabilityAndPrewarm()
                return newlyCached
            }
        }
        return newlyCached
        #else
        return 0
        #endif
    }

    #if canImport(Translation)
    @available(macOS 15.0, *)
    private func queryInstalledSourcesToZhHans() async -> Set<String> {
        let target = Locale.Language(identifier: "zh-Hans")
        return await withTaskGroup(of: String?.self) { group in
            for code in Self.candidateSources {
                group.addTask {
                    let availability = LanguageAvailability()
                    let status = await availability.status(from: Locale.Language(identifier: code), to: target)
                    return status == .installed ? code : nil
                }
            }
            var installed = Set<String>()
            for await code in group {
                if let code {
                    installed.insert(code)
                }
            }
            return installed
        }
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
            // 若持久化的已装语言包缓存已过期（例如用户在系统设置卸载了语言包），后台立即刷新并自愈。
            refreshAvailabilityAndPrewarm()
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
        let translated = await MacOS15TranslationBridge.shared.translate(
            items: items,
            source: Locale.Language(identifier: sourceIdentifier),
            target: target
        )
        if translated.isEmpty && !Task.isCancelled {
            // macOS 15 路径下若持久化语言包缓存已失效，后台立即刷新并自愈。
            refreshAvailabilityAndPrewarm()
        }
        return translated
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

    private enum BlockLanguageClassification {
        case passthrough
        case strongNonLatin(String)
        case unsupportedNonLatin
        case latin(code: String?, confidence: Double, pureASCII: Bool, charCount: Int, wordCount: Int, isFallback: Bool)
    }

    /// 批量语种判定（带选区文档级语种先验）：
    /// - 强非拉丁文字（日/韩/俄/阿/泰/印/越/希腊等）绝不被拉丁主语种覆盖；
    /// - 仅高置信块（confidence >= 0.65 且非兜底）参与选举主语种，防止法/德菜单借兜底反向推举出英文主语种；
    /// - 高置信非英文长句（即使纯 ASCII，如德/意/瑞典语完整句子）绝不被强行改判为英文。
    func resolveSourceLanguages(for texts: [String], installed: Set<String>) -> [String?] {
        guard !texts.isEmpty else { return [] }
        let classifications = texts.map { classifyBlockLanguage($0) }

        var highConfidenceLatinCounts: [String: Int] = [:]
        var highConfidenceLatinChars: [String: Int] = [:]
        var totalLatinBlocks = 0
        var totalLatinChars = 0

        for item in classifications {
            if case let .latin(code, confidence, _, charCount, _, isFallback) = item {
                totalLatinBlocks += 1
                totalLatinChars += charCount
                if !isFallback, confidence >= 0.65, let code {
                    highConfidenceLatinCounts[code, default: 0] += 1
                    highConfidenceLatinChars[code, default: 0] += charCount
                }
            }
        }

        let dominantLatin: String? = {
            guard totalLatinBlocks >= 2,
                  let (lang, count) = highConfidenceLatinCounts.max(by: { $0.value < $1.value }) else {
                return nil
            }
            let chars = highConfidenceLatinChars[lang] ?? 0
            let blockRatio = Double(count) / Double(totalLatinBlocks)
            let charRatio = Double(chars) / Double(max(totalLatinChars, 1))
            if (count >= 2 && blockRatio >= 0.60)
                || (count >= 1 && charRatio >= 0.72 && chars >= 40) {
                return lang
            }
            return nil
        }()

        return classifications.map { item in
            switch item {
            case .passthrough, .unsupportedNonLatin:
                return nil
            case .strongNonLatin(let code):
                return code
            case let .latin(code, confidence, pureASCII, charCount, wordCount, isFallback):
                // 高置信明确命中某语种且与文档主语种一致或已安装，直接采用。
                if !isFallback, confidence >= 0.65, let code, installed.contains(code) {
                    return code
                }
                if let dominant = dominantLatin {
                    if pureASCII {
                        // 仅对低置信、兜底或极短词块（<= 16 字符且 <= 2 词且非极高置信）套用文档主语种；
                        // 既把英文文档里的短词归入 en，也把法/德菜单里的短兜底词（如 "Bonjour"/"Mode"）归回法/德语而非误送英文包；
                        // 高置信多词外语整句（如纯 ASCII 德/意/瑞典语长句）绝不覆盖。
                        if isFallback || confidence < 0.65 || (wordCount <= 2 && charCount <= 16 && confidence < 0.90) {
                            return dominant
                        }
                    } else if installed.contains(dominant) {
                        // 英文文档中的 1–2 词重音借词/人地名（如 Résumé / Café / São Paulo）归入已装主语种；
                        // 真正的法/德/西短语或句子（如 "Paramètres avancés" 或完整外语长句）仍保留原语种交云端处理。
                        if (wordCount <= 2 && charCount <= 16) || (charCount <= 40 && confidence < 0.85) {
                            return dominant
                        }
                    }
                }
                return code
            }
        }
    }

    func detectSourceLanguage(for text: String) -> String? {
        switch classifyBlockLanguage(text) {
        case .passthrough, .unsupportedNonLatin:
            return nil
        case .strongNonLatin(let code):
            return code
        case let .latin(code, _, _, _, _, _):
            return code
        }
    }

    private func classifyBlockLanguage(_ text: String) -> BlockLanguageClassification {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !shouldKeepUntranslatedLocally(trimmed) else {
            return .passthrough
        }
        // 1. 强非拉丁脚本特征（零误判、微秒级）
        let scalars = trimmed.unicodeScalars
        if scalars.contains(where: { (0x3040...0x30FF).contains($0.value) || (0x31F0...0x31FF).contains($0.value) }) {
            return .strongNonLatin("ja")
        }
        if scalars.contains(where: { (0xAC00...0xD7AF).contains($0.value) || (0x1100...0x11FF).contains($0.value) }) {
            return .strongNonLatin("ko")
        }
        if scalars.contains(where: { (0x0400...0x04FF).contains($0.value) }) {
            return .strongNonLatin("ru")
        }
        if scalars.contains(where: { (0x0600...0x06FF).contains($0.value) }) {
            return .strongNonLatin("ar")
        }
        if scalars.contains(where: { (0x0E00...0x0E7F).contains($0.value) }) {
            return .strongNonLatin("th")
        }
        if scalars.contains(where: { (0x0900...0x097F).contains($0.value) }) {
            return .strongNonLatin("hi")
        }
        if scalars.contains(where: { (0x1E00...0x1EFF).contains($0.value) }) {
            return .strongNonLatin("vi")
        }
        // 希腊文、希伯来文等不支持离线直翻或易误判为英语的脚本直接交由云端处理。
        let hasOtherNonLatinLetter = scalars.contains { scalar in
            guard CharacterSet.letters.contains(scalar) else { return false }
            let v = scalar.value
            let isHan = (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xF900...0xFAFF).contains(v)
            let isLatin = (65...90).contains(v) || (97...122).contains(v) || (0x00C0...0x024F).contains(v)
            return !isHan && !isLatin
        }
        if hasOtherNonLatinLetter {
            return .unsupportedNonLatin
        }

        // 2. 去掉中文汉字后用 NLLanguageRecognizer 识别拉丁语系（防止中英混排被判成 zh-Hans）
        let foreignPart = String(scalars.filter { scalar in
            !((0x3400...0x4DBF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value))
        }).trimmingCharacters(in: .whitespacesAndNewlines)

        guard !foreignPart.isEmpty else { return .passthrough }

        let recognizer = NLLanguageRecognizer()
        recognizer.processString(foreignPart)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 3)
        let best = hypotheses.max(by: { $0.value < $1.value })
        let englishProb = hypotheses[.english] ?? 0

        let isPureASCIILatin = !foreignPart.unicodeScalars.contains { scalar in
            CharacterSet.letters.contains(scalar) && !((65...90).contains(scalar.value) || (97...122).contains(scalar.value))
        }
        let wordCount = foreignPart.split(whereSeparator: \.isWhitespace).count
        let isShortPureASCII = isPureASCIILatin && foreignPart.count <= 28 && wordCount <= 3

        if let best {
            if let mapped = mapNLLanguage(best.key) {
                if mapped == "en", best.value >= 0.65 {
                    return .latin(code: "en", confidence: best.value, pureASCII: isPureASCIILatin, charCount: foreignPart.count, wordCount: wordCount, isFallback: false)
                }
                if mapped != "en" {
                    // 短纯 ASCII 词：真实外语 UI 词（如 Annuler/Fermer/Guardar/Willkommen）在 NLLanguageRecognizer 中
                    // 具有 best >= 0.65 且 en < 0.08；而中英法共用词（Profile/Mode/Version）en >= 0.08 或 best < 0.65。
                    if isShortPureASCII {
                        if best.value >= 0.65 && englishProb < 0.08 {
                            return .latin(code: mapped, confidence: best.value, pureASCII: true, charCount: foreignPart.count, wordCount: wordCount, isFallback: false)
                        }
                        return .latin(code: "en", confidence: max(englishProb, 0.35), pureASCII: true, charCount: foreignPart.count, wordCount: wordCount, isFallback: true)
                    }
                    if best.value >= 0.65 {
                        return .latin(code: mapped, confidence: best.value, pureASCII: isPureASCIILatin, charCount: foreignPart.count, wordCount: wordCount, isFallback: false)
                    }
                    if !isPureASCIILatin && best.value >= 0.45 {
                        return .latin(code: mapped, confidence: best.value, pureASCII: false, charCount: foreignPart.count, wordCount: wordCount, isFallback: false)
                    }
                }
            } else if best.value >= 0.65 && englishProb < 0.08 {
                // 未纳入离线候选列表的高置信拉丁语种（如瑞典语、丹麦语、挪威语等），绝不强行当作英文直翻。
                return .latin(code: nil, confidence: best.value, pureASCII: isPureASCIILatin, charCount: foreignPart.count, wordCount: wordCount, isFallback: false)
            }
        }

        // 仅对低置信纯 ASCII 短 UI 词条按英文兜底（标记为 isFallback，不参与主语种选举）。
        if isPureASCIILatin {
            return .latin(code: "en", confidence: max(englishProb, 0.35), pureASCII: true, charCount: foreignPart.count, wordCount: wordCount, isFallback: true)
        }
        return .latin(code: nil, confidence: best?.value ?? 0, pureASCII: false, charCount: foreignPart.count, wordCount: wordCount, isFallback: true)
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

    enum SpeculativeResult: Sendable {
        case translated(String)
        case stopped
        case failed
    }

    /// 拖拽期单条投机预翻译：在获得独占令牌后再次校验 `shouldContinue()`，
    /// 绝不因合作式停止或任务取消拆毁热态会话，确保松手瞬间零冷启开销。
    func translateSingleSpeculative(
        text: String,
        sourceIdentifier: String,
        shouldContinue: @escaping @Sendable () -> Bool
    ) async -> SpeculativeResult {
        guard !Task.isCancelled, shouldContinue() else { return .stopped }
        await acquireTurn()
        defer { releaseTurn() }
        guard !Task.isCancelled, shouldContinue() else { return .stopped }

        do {
            let response: TranslationSession.Response
            if #available(macOS 26.4, *) {
                let attributed = AppleTranslationEngine.makeProtectedAttributedString(
                    text,
                    sourceIdentifier: sourceIdentifier
                )
                response = try await session.translate(attributed)
            } else {
                response = try await session.translate(text)
            }
            let translated = response.targetText.trimmingCharacters(in: .whitespacesAndNewlines)
            return translated.isEmpty ? .failed : .translated(translated)
        } catch {
            if error is CancellationError || Task.isCancelled || !shouldContinue() {
                return .stopped
            }
            resetSession()
            return .failed
        }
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

        if items.count == 1 {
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
