import CoreGraphics
import Foundation

@main
struct TranslationContentPlannerSmoke {
    static func main() throws {
        try assertChineseOnlyIsExcluded()
        try assertChineseOnlyBlocksRemainInMixedRenderDocument()
        try assertMixedTextOnlyKeepsEnglishRuns()
        try assertEnglishOnlyStaysSingleItem()
        try assertIsolatedEnglishPhraseStaysLocal()
        try assertLightMixedContentReflowsAsOneSemanticBlock()
        try assertChineseDominantContentOnlyReplacesEnglishRuns()
        try assertSeparatedEnglishRunsDoNotCoverProtectedText()
        try assertCommonNonLatinLanguagesAreIncluded()
        try assertPartialTranslationsKeepIndependentBlocks()
        try assertNearbyRingTextBecomesBoundedContext()
        try assertNearbyContextIsLimitedToShortSelections()
        try assertWrappedHeadingAndParagraphFormSemanticBlocks()
        try assertColumnsStayIndependent()
        try assertSentenceContinuationMergesWithoutAbsorbingNearbyLegend()
        try assertNearbyBadgeStaysIndependent()
        try assertWrappedProseWithDigitLineStartMergesIntoOneParagraph()
        try assertHeadingsMetricsAndNumberedListsStaySeparate()
        try assertDescenderlessTailLineMergesWithoutMergingNextParagraph()
        print("Translation content planner smoke test passed.")
    }

    private static func assertChineseOnlyIsExcluded() throws {
        let plan = TranslationContentPlan.make(from: [block("已经是中文")])
        guard plan.sourceTexts == ["已经是中文"],
              plan.applying(["已经是中文"])?.map(\.translatedText) == ["已经是中文"] else {
            throw TestFailure("Chinese-only blocks must not be sent, but must remain in the render document")
        }
    }

    private static func assertChineseOnlyBlocksRemainInMixedRenderDocument() throws {
        let plan = TranslationContentPlan.make(from: [
            block("智能体指数已更新", x: 10, y: 10),
            block("Intelligence Index", x: 10, y: 50)
        ])
        guard plan.sourceTexts == ["智能体指数已更新", "Intelligence Index"],
              plan.applying(["智能体指数已更新", "智能体指数"])?.map(\.translatedText) == ["智能体指数已更新", "智能体指数"] else {
            throw TestFailure("Mixed render documents must retain Chinese-only blocks without sending them to the API")
        }
    }

    private static func assertMixedTextOnlyKeepsEnglishRuns() throws {
        let plan = TranslationContentPlan.make(from: [
            block("English", x: 80, y: 20, width: 120),
            block("More", x: 250, y: 20, width: 80)
        ])
        guard plan.sourceTexts == ["English", "More"],
              plan.applying(["英语", "更多"])?.map(\.translatedText) == ["英语", "更多"] else {
            throw TestFailure("Mixed-language selection must send and cover English runs only: \(plan.sourceTexts)")
        }
    }

    private static func assertEnglishOnlyStaysSingleItem() throws {
        let plan = TranslationContentPlan.make(from: [block("  Open settings  ")])
        guard plan.sourceTexts == ["Open settings"],
              plan.applying(["打开设置"])?.map(\.translatedText) == ["打开设置"] else {
            throw TestFailure("English-only block should remain one trimmed semantic item")
        }
    }

    private static func assertIsolatedEnglishPhraseStaysLocal() throws {
        let source = block(
            "Open settings",
            width: 140,
            englishRuns: [
                run("Open", x: 10, width: 42),
                run("settings", x: 58, width: 72)
            ]
        )
        let plan = TranslationContentPlan.make(from: [source])
        let translated = plan.applying(["打开设置"])
        guard plan.sourceTexts == ["Open settings"],
              translated?.first?.original.boundingBox == source.boundingBox else {
            throw TestFailure("Isolated English phrase should stay localized: \(plan.sourceTexts)")
        }
    }

    private static func assertLightMixedContentReflowsAsOneSemanticBlock() throws {
        let sourceText = "AI 模型 recommendations for teams"
        let source = block(
            sourceText,
            width: 360,
            englishRuns: [
                run("AI", x: 10, width: 24),
                run("recommendations", x: 80, width: 130),
                run("for", x: 218, width: 30),
                run("teams", x: 256, width: 54)
            ]
        )
        let plan = TranslationContentPlan.make(from: [source])
        guard plan.sourceTexts == [sourceText],
              plan.applying(["AI 模型团队推荐方案"])?.first?.original.boundingBox == source.boundingBox else {
            throw TestFailure("Light mixed content should be semantically reflowed as one block: \(plan.sourceTexts)")
        }
    }

    private static func assertChineseDominantContentOnlyReplacesEnglishRuns() throws {
        let source = block(
            "请点击 Settings 打开设置页面",
            width: 300,
            englishRuns: [run("Settings", x: 88, width: 76)]
        )
        let plan = TranslationContentPlan.make(from: [source])
        guard plan.sourceTexts == ["请点击 Settings 打开设置页面"],
              plan.applying(["请点击设置打开设置页面"])?.first?.original.boundingBox == source.boundingBox else {
            throw TestFailure("Chinese content must remain protected while the full semantic line is translated: \(plan.sourceTexts)")
        }
    }

    private static func assertSeparatedEnglishRunsDoNotCoverProtectedText() throws {
        let source = block(
            "请点击 Open 中文内容 Settings 打开页面",
            width: 360,
            englishRuns: [
                run("Open", x: 70, width: 42),
                run("Settings", x: 220, width: 76)
            ]
        )
        let plan = TranslationContentPlan.make(from: [source])
        guard plan.sourceTexts == ["请点击 Open 中文内容 Settings 打开页面"] else {
            throw TestFailure("Mixed-language content must stay one protected semantic record: \(plan.sourceTexts)")
        }
    }

    private static func assertCommonNonLatinLanguagesAreIncluded() throws {
        let sources = ["Привет мир", "これはテストです", "안녕하세요", "مرحبا بالعالم"]
        let plan = TranslationContentPlan.make(from: sources.enumerated().map { index, text in
            block(text, x: 10, y: CGFloat(index * 32), width: 220)
        })
        guard plan.sourceTexts == sources else {
            throw TestFailure("Non-Latin language blocks must be sent for translation: \(plan.sourceTexts)")
        }
    }

    private static func assertPartialTranslationsKeepIndependentBlocks() throws {
        let plan = TranslationContentPlan.make(from: [
            block("Release update"),
            block("Page title"),
            block("Feature description")
        ])
        let translated = plan.applyingAvailable(["版本更新", nil, "功能说明"])
        guard translated?.map(\.translatedText) == ["版本更新", "功能说明"] else {
            throw TestFailure("Unavailable items must not discard independent successful blocks")
        }
    }

    private static func assertNearbyRingTextBecomesBoundedContext() throws {
        let context = TranslationContextBuilder.make(
            from: [
                block("Release the mouse button to finish selecting", x: 10, y: 5),
                block("Release", x: 10, y: 40),
                block("Release the mouse button to finish selecting", x: 10, y: 75),
                block("● ± □", x: 10, y: 110)
            ],
            excluding: ["Release"]
        )
        guard context == ["Release the mouse button to finish selecting"] else {
            throw TestFailure("Expected nearby OCR ring text to become deduplicated context only: \(context)")
        }
    }

    private static func assertNearbyContextIsLimitedToShortSelections() throws {
        let shortPlan = TranslationContentPlan.make(from: [block("Release")])
        let longPlan = TranslationContentPlan.make(from: [block(String(repeating: "Long document text ", count: 40))])
        guard shortPlan.shouldUseNearbyContext, !longPlan.shouldUseNearbyContext else {
            throw TestFailure("Nearby OCR context must be limited to short selections")
        }
    }

    private static func assertWrappedHeadingAndParagraphFormSemanticBlocks() throws {
        let grouped = SemanticTextGrouper.merge([
            block("Independent", x: 16, y: 63, width: 863, height: 159),
            block("analysis of AI", x: 17, y: 220, width: 928, height: 166),
            block("Understand the AI landscape to choose the best", x: 22, y: 404, width: 800, height: 36),
            block("model and provider for your use case", x: 20, y: 452, width: 615, height: 51)
        ])
        guard grouped.map(\.text) == [
            "Independent analysis of AI",
            "Understand the AI landscape to choose the best model and provider for your use case"
        ] else {
            throw TestFailure("Wrapped semantic regions were not reconstructed: \(grouped.map(\.text))")
        }
    }

    private static func assertColumnsStayIndependent() throws {
        let grouped = SemanticTextGrouper.merge([
            block("Personalized", x: 48, y: 122, width: 200, height: 32),
            block("Explore agents", x: 516, y: 122, width: 226, height: 37),
            block("Explore premium", x: 980, y: 122, width: 268, height: 38),
            block("model", x: 50, y: 178, width: 98, height: 32),
            block("for general work", x: 512, y: 178, width: 262, height: 36),
            block("plans", x: 976, y: 178, width: 88, height: 38),
            block("recommender", x: 48, y: 234, width: 218, height: 32)
        ])
        guard grouped.map(\.text) == [
            "Personalized model recommender",
            "Explore agents for general work",
            "Explore premium plans"
        ] else {
            throw TestFailure("Independent columns were merged or reordered: \(grouped.map(\.text))")
        }
    }

    private static func assertSentenceContinuationMergesWithoutAbsorbingNearbyLegend() throws {
        let grouped = SemanticTextGrouper.merge([
            block("Explore agents", x: 512, y: 122, width: 230, height: 37),
            block("for general work,", x: 512, y: 178, width: 260, height: 36),
            block("coding, customer", x: 512, y: 234, width: 250, height: 36),
            block("support, and", x: 512, y: 290, width: 210, height: 36),
            block("more", x: 514, y: 348, width: 84, height: 24),
            block("Estimate (independent evaluation forthcoming)", x: 28, y: 406, width: 658, height: 30),
            block("Proprietary", x: 58, y: 450, width: 159, height: 41),
            block("Open Weights", x: 247, y: 450, width: 200, height: 41)
        ])
        guard grouped.map(\.text) == [
            "Explore agents for general work, coding, customer support, and more",
            "Estimate (independent evaluation forthcoming)",
            "Proprietary",
            "Open Weights"
        ] else {
            throw TestFailure("Sentence continuation or neighboring labels were grouped incorrectly: \(grouped.map(\.text))")
        }
    }

    private static func assertNearbyBadgeStaysIndependent() throws {
        let grouped = SemanticTextGrouper.merge([
            block("Intelligence", x: 88, y: 28, width: 294, height: 44),
            block("Updated", x: 408, y: 28, width: 128, height: 44),
            block("GDPval-", x: 80, y: 120, width: 120, height: 30),
            block("AA v2", x: 220, y: 120, width: 80, height: 30)
        ])
        guard grouped.map(\.text) == ["Intelligence", "Updated", "GDPval- AA v2"] else {
            throw TestFailure("Nearby badges or continued identifiers were grouped incorrectly: \(grouped.map(\.text))")
        }
    }

    private static func assertWrappedProseWithDigitLineStartMergesIntoOneParagraph() throws {
        // 复现真实长文：第一行以词尾结束，第二行以数字 2000. 开头，行距约 0.65x 字高；
        // 第三行短尾句 ahead of time. 紧随其后；第二段与第一段之间有明显段间距。
        let grouped = SemanticTextGrouper.merge([
            block("Short Heading", x: 30, y: 10, width: 190, height: 26),
            block("You probably remember Y2K. The world worried computers would fail when the clock hit", x: 30, y: 54, width: 880, height: 26),
            block("2000. Then midnight came and almost nothing happened, because engineers did the work", x: 30, y: 97, width: 870, height: 26),
            block("ahead of time.", x: 30, y: 140, width: 150, height: 26),
            block("Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which", x: 30, y: 212, width: 880, height: 26),
            block("quantum computers are able to break the asymmetric encryption.", x: 30, y: 255, width: 650, height: 26)
        ])
        guard grouped.map(\.text) == [
            "Short Heading",
            "You probably remember Y2K. The world worried computers would fail when the clock hit 2000. Then midnight came and almost nothing happened, because engineers did the work ahead of time.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which quantum computers are able to break the asymmetric encryption."
        ] else {
            throw TestFailure("Wrapped prose paragraph with digit line start was not grouped cleanly: \(grouped.map(\.text))")
        }
    }

    private static func assertHeadingsMetricsAndNumberedListsStaySeparate() throws {
        let grouped = SemanticTextGrouper.merge([
            block("Monthly Active Users", x: 30, y: 10, width: 280, height: 34),
            block("1,234 active", x: 30, y: 56, width: 160, height: 22),
            block("1. Install all required build dependencies first", x: 30, y: 120, width: 520, height: 24),
            block("2. Run the automated verification test suite now", x: 30, y: 158, width: 530, height: 24)
        ])
        guard grouped.map(\.text) == [
            "Monthly Active Users",
            "1,234 active",
            "1. Install all required build dependencies first",
            "2. Run the automated verification test suite now"
        ] else {
            throw TestFailure("Headings, metrics, or numbered list items must not merge together: \(grouped.map(\.text))")
        }
    }

    private static func assertDescenderlessTailLineMergesWithoutMergingNextParagraph() throws {
        // 复现 Vision OCR 对无下伸字母（g/p/q/y）行紧贴裁框导致行高偏矮（21px vs 28px）且行距比 > 0.95 的真实场景：
        // "did the work" 与 "ahead of time." 必须合并，而下一段段间距更大的段落必须保持独立。
        let grouped = SemanticTextGrouper.merge([
            block("You probably remember Y2K. The world worried computers would fail when the clock hit", x: 30, y: 10, width: 880, height: 28),
            block("2000. Then midnight came and almost nothing happened, because engineers did the work", x: 30, y: 54, width: 860, height: 21),
            block("ahead of time.", x: 30, y: 98, width: 165, height: 21),
            block("Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which", x: 30, y: 170, width: 880, height: 28),
            block("quantum computers are able to break the asymmetric encryption.", x: 30, y: 214, width: 650, height: 28)
        ])
        guard grouped.map(\.text) == [
            "You probably remember Y2K. The world worried computers would fail when the clock hit 2000. Then midnight came and almost nothing happened, because engineers did the work ahead of time.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which quantum computers are able to break the asymmetric encryption."
        ] else {
            throw TestFailure("Descenderless tail line must merge into paragraph without absorbing next paragraph: \(grouped.map(\.text))")
        }

        // 即使仅局部框选两行无下伸字母续句，也必须合并为同一语义块。
        let twoLineOnly = SemanticTextGrouper.merge([
            block("because engineers did the work", x: 30, y: 54, width: 320, height: 21),
            block("ahead of time.", x: 30, y: 98, width: 165, height: 21)
        ])
        guard twoLineOnly.map(\.text) == ["because engineers did the work ahead of time."] else {
            throw TestFailure("Standalone two-line descenderless continuation must merge cleanly: \(twoLineOnly.map(\.text))")
        }

        // 对抗回归：H3 标题+正文、长指标标题+数字、以及句末带句号的独立段落+小写开头新段（如 macOS...）绝不能误合并。
        let headingAndBody = SemanticTextGrouper.merge([
            block("How Quantum Computers Break Encryption", x: 30, y: 10, width: 420, height: 34),
            block("Encryption has had an analogous version since the 1990s.", x: 30, y: 66, width: 520, height: 24)
        ])
        guard headingAndBody.count == 2 else {
            throw TestFailure("H3 heading above body text must stay separate: \(headingAndBody.map(\.text))")
        }

        let metricHeading = SemanticTextGrouper.merge([
            block("Monthly Active Developers", x: 30, y: 10, width: 340, height: 32),
            block("1,234 active", x: 30, y: 56, width: 160, height: 22)
        ])
        guard metricHeading.count == 2 else {
            throw TestFailure("Metric heading and value must stay separate: \(metricHeading.map(\.text))")
        }

        let separateLowercaseParagraph = SemanticTextGrouper.merge([
            block("First paragraph ends completely here.", x: 30, y: 10, width: 460, height: 28),
            block("macOS 26.4 adds native low-latency translation.", x: 30, y: 72, width: 480, height: 28)
        ])
        guard separateLowercaseParagraph.count == 2 else {
            throw TestFailure("Separate paragraph starting lowercase after period + paragraph gap must stay separate: \(separateLowercaseParagraph.map(\.text))")
        }
    }

    private static func block(
        _ text: String,
        x: CGFloat = 10,
        y: CGFloat = 10,
        width: CGFloat = 200,
        height: CGFloat = 24,
        englishRuns: [TextRun] = []
    ) -> TextBlock {
        TextBlock(
            text: text,
            boundingBox: CGRect(x: x, y: y, width: width, height: height),
            detectedLanguage: "und",
            englishRuns: englishRuns
        )
    }

    private static func run(
        _ text: String,
        x: CGFloat,
        y: CGFloat = 10,
        width: CGFloat,
        height: CGFloat = 24
    ) -> TextRun {
        TextRun(text: text, boundingBox: CGRect(x: x, y: y, width: width, height: height))
    }
}

private struct TestFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
