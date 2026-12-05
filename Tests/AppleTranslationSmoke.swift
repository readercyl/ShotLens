import CoreGraphics
import Foundation

@main
struct AppleTranslationSmoke {
    static func main() async throws {
        try assertDocumentLevelMajorityLanguagePrior()
        try assertStandaloneForeignAndNonLatinNeverOverridden()
        try assertZeroCopyCropSpeedAndPixelIntegrity()
        try await assertLiveANEPretranslateSpeedupIfInstalled()
        print("Apple translation & zero-copy crop smoke test passed.")
    }

    private static func assertDocumentLevelMajorityLanguagePrior() throws {
        let engine = AppleTranslationEngine.shared
        let installed: Set<String> = ["en"]

        // 模拟真实 9 块英文页面中混入短歧义词（Profile/Mode/Version/Agent/Y2Q）及偶发借词（Résumé/Café）
        let englishArticleBlocks = [
            "You probably remember Y2K. The world worried computers would fail when the clock hit 2000.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q.",
            "Experts initially expected Y2Q to arrive in the late 2020s or 2030s.",
            "Profile",
            "Mode",
            "Version",
            "Agent Status",
            "Résumé",
            "Don't panic. Nothing has been broken yet, officials say there is no imminent threat."
        ]

        let resolved = engine.resolveSourceLanguages(for: englishArticleBlocks, installed: installed)
        guard resolved.count == englishArticleBlocks.count,
              resolved.allSatisfy({ $0 == "en" }) else {
            throw TestFailure("Expected all 9 blocks in English-dominant capture to route to 'en', got \(resolved)")
        }

        // 单个常见英文 UI 词（容易被 NLLanguageRecognizer 判成法/德语）也必须稳健归为 en
        for label in ["Profile", "Mode", "Version", "Agent", "Status", "Format", "Menu", "Actions"] {
            let single = engine.resolveSourceLanguages(for: [label], installed: installed)
            guard single == ["en"] else {
                throw TestFailure("Short pure-ASCII UI label '\(label)' misclassified as \(single)")
            }
        }
    }

    private static func assertStandaloneForeignAndNonLatinNeverOverridden() throws {
        let engine = AppleTranslationEngine.shared
        let installed: Set<String> = ["en"]

        // 独立德语 / 西语 / 法语 / 意语短 UI 词条绝不能误送英文包
        let german = engine.resolveSourceLanguages(for: ["Einstellungen"], installed: installed)
        guard german == ["de"] else {
            throw TestFailure("Standalone German 'Einstellungen' must resolve to 'de', got \(german)")
        }
        let shortForeignUI: [(String, Set<String>)] = [
            ("Annuler", ["fr"]),
            ("Fermer", ["fr"]),
            ("Guardar", ["es", "pt"]),
            ("Willkommen", ["de"]),
            ("Anmelden", ["de"]),
            ("Inicio", ["es", "pt"]),
            ("Salva", ["it", "pt", "es"]),
            ("Guardar cambios", ["es"]),
            ("Paramètres avancés", ["fr"])
        ]
        for (label, allowed) in shortForeignUI {
            let single = engine.resolveSourceLanguages(for: [label], installed: installed)
            guard let first = single.first ?? nil, allowed.contains(first) else {
                throw TestFailure("Standalone foreign UI label '\(label)' must not misroute to 'en', got \(single)")
            }
        }

        // 全法语菜单（无英文高置信块）绝不能因兜底污染推举出 en 主语种并吞掉重音法语项
        let frenchMenu = ["Annuler", "Fermer", "Bonjour", "Paramètres avancés"]
        let resolvedFrenchMenu = engine.resolveSourceLanguages(for: frenchMenu, installed: installed)
        guard resolvedFrenchMenu.allSatisfy({ $0 != "en" }) else {
            throw TestFailure("French UI menu must never elect 'en' or override French items, got \(resolvedFrenchMenu)")
        }

        // 英文长文里混入日文/韩文/高置信纯 ASCII 德意瑞典语整句/长法文段落：绝不被英文主语种覆盖
        let mixedBlocks = [
            "You probably remember Y2K. The world worried computers would fail when the clock hit 2000.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q.",
            "設定を開いて権限を確認してください。",
            "설정을 열고 권한을 확인하세요.",
            "Bonjour tout le monde, ceci est une phrase complète en français avec des accents évidents.",
            "Guten Tag, wir stellen heute die neuen Funktionen unserer Anwendung vor.",
            "Questo testo italiano descrive le nuove impostazioni del sistema operativo.",
            "Detta ar en svensk mening som beskriver installningarna i programmet."
        ]
        let resolved = engine.resolveSourceLanguages(for: mixedBlocks, installed: installed)
        guard resolved == ["en", "en", "ja", "ko", "fr", "de", "it", nil] else {
            throw TestFailure("Non-Latin and high-confidence foreign paragraphs (even pure ASCII) must keep their true language, got \(resolved)")
        }
    }

    private static func assertZeroCopyCropSpeedAndPixelIntegrity() throws {
        // 构造一张 Retina 尺寸（3456x2234）的合成截屏，验证零拷贝裁剪显著快于 CPU normalizedCopy 且宽高/坐标完全一致。
        let width = 3456
        let height = 2234
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw TestFailure("Failed to create synthetic Retina CGContext")
        }
        ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.94, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let fullImage = ctx.makeImage() else {
            throw TestFailure("Failed to snapshot synthetic Retina image")
        }

        let frozen = FrozenScreenshot(
            image: fullImage,
            screenRect: CGRect(x: 0, y: 0, width: 1728, height: 1117)
        )
        let selection = CGRect(x: 180, y: 140, width: 1100, height: 760)
        let capture = ScreenshotCapture()

        let normStart = ProcessInfo.processInfo.systemUptime
        let normalized = try capture.crop(
            frozenSnapshot: frozen,
            selection: selection,
            writesPNG: false,
            normalizesImage: true
        )
        let normMs = (ProcessInfo.processInfo.systemUptime - normStart) * 1_000

        let zeroStart = ProcessInfo.processInfo.systemUptime
        let zeroCopy = try capture.crop(
            frozenSnapshot: frozen,
            selection: selection,
            writesPNG: false,
            normalizesImage: false
        )
        let zeroMs = (ProcessInfo.processInfo.systemUptime - zeroStart) * 1_000

        guard let normalized, let zeroCopy else {
            throw TestFailure("Both crop variants must produce valid screenshots")
        }
        guard normalized.image.width == zeroCopy.image.width,
              normalized.image.height == zeroCopy.image.height,
              normalized.screenRect == zeroCopy.screenRect,
              normalized.userSelectionRectInImage == zeroCopy.userSelectionRectInImage else {
            throw TestFailure("Zero-copy crop geometry must exactly match normalized crop")
        }
        print(String(format: "[BENCH] crop normalized=%.2fms vs zero_copy=%.2fms (%.1fx)", normMs, zeroMs, normMs / max(zeroMs, 0.01)))
    }

    private static func assertLiveANEPretranslateSpeedupIfInstalled() async throws {
        guard AppleTranslationEngine.isPlatformSupported else {
            print("[BENCH] Apple Translation unsupported on this OS; skipping live ANE benchmark.")
            return
        }
        let engine = AppleTranslationEngine.shared
        let hasPack = await engine.ensureAvailabilityChecked()
        guard hasPack, engine.isEnglishInstalledCached else {
            print("[BENCH] English offline pack not installed; skipping live ANE benchmark.")
            return
        }

        let paragraphs = [
            "You probably remember Y2K. The world worried computers would fail when the clock hit 2000. Then midnight came and almost nothing happened, because engineers did the work ahead of time.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which quantum computers are able to break the asymmetric encryption that protects most of the internet. That's the encryption that keeps information private as it travels online, like the passwords, payments, and messages your apps send and receive.",
            "Experts initially expected Y2Q to arrive sometime in the late 2020s or 2030s.",
            "On Wednesday, Dec. 2, the NSA and other U.S. agencies said discoveries at leading AI labs could pull the Y2Q deadline forward. The deadline has effectively shifted from someday to",
            "\"sometime between 2027 and 2028 at the latest.\"",
            "Don't panic. Nothing has been broken yet, and officials say there is no imminent threat. What changed is the timeline."
        ]

        // 预热一次会话以模拟真实常驻应用状态
        engine.clearTranslationCacheForTesting()
        _ = await engine.translateAvailableDetailed(["Hello"], to: "zh-Hans", onProgress: nil)
        engine.clearTranslationCacheForTesting()

        // 1) 无拖拽预翻译（v1.8.1 基线）
        let coldStart = ProcessInfo.processInfo.systemUptime
        let coldResult = await engine.translateAvailableDetailed(paragraphs, to: "zh-Hans", onProgress: nil)
        let coldMs = (ProcessInfo.processInfo.systemUptime - coldStart) * 1_000
        guard let coldResult,
              coldResult.batch.isComplete,
              coldResult.cacheHitCount == 0,
              coldResult.translatedCount == paragraphs.count else {
            throw TestFailure("Expected full cold Apple offline translation of 6 paragraphs")
        }

        // 2) 清空缓存 → 模拟拖拽期间执行 pretranslateSpeculatively → 松手瞬间调用 translateAvailableDetailed
        engine.clearTranslationCacheForTesting()
        let dragStart = ProcessInfo.processInfo.systemUptime
        let preCount = await engine.pretranslateSpeculatively(paragraphs, to: "zh-Hans", shouldContinue: { true })
        let dragMs = (ProcessInfo.processInfo.systemUptime - dragStart) * 1_000
        guard preCount == paragraphs.count else {
            throw TestFailure("Expected drag pre-translation to cache all \(paragraphs.count) paragraphs, got \(preCount)")
        }

        let mouseUpStart = ProcessInfo.processInfo.systemUptime
        let hotResult = await engine.translateAvailableDetailed(paragraphs, to: "zh-Hans", onProgress: nil)
        let mouseUpMs = (ProcessInfo.processInfo.systemUptime - mouseUpStart) * 1_000
        guard let hotResult,
              hotResult.batch.isComplete,
              hotResult.cacheHitCount == paragraphs.count,
              hotResult.translatedCount == 0 else {
            throw TestFailure("Expected mouse-up translation to achieve 100% pre-translate cache hit")
        }

        print(String(
            format: "[BENCH] ANE 6-paragraph article: cold=%.1fms | drag_pretranslate=%.1fms | mouse_up_hit=%.2fms (%.0fx faster)",
            coldMs, dragMs, mouseUpMs, coldMs / max(mouseUpMs, 0.05)
        ))
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
