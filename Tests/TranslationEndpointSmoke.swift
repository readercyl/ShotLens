import Foundation

@main
struct TranslationEndpointSmoke {
    private static func assertFailedSecretWritePreservesConfiguration() throws {
        let store = InMemoryTranslationSecretStore()
        TranslationSettings.installSecretStoreForTesting(store)
        defer {
            store.rejectWrites = false
            TranslationSettings.resetSavedConfiguration()
        }
        let original = TranslationSettings(apiEndpoint: "https://old.example/v1", apiKey: "old-key", model: "old-model")
        let replacement = TranslationSettings(apiEndpoint: "https://new.example/v1", apiKey: "new-key", model: "new-model")
        guard original.save() else { throw TestFailure("Could not prepare saved configuration") }

        store.rejectWrites = true
        guard !replacement.save(), TranslationSettings.load() == original,
              !TranslationSettings.clearSavedConfiguration(), TranslationSettings.load() == original,
              !TranslationSettings.resetSavedConfiguration(), TranslationSettings.load() == original else {
            throw TestFailure("A failed credential write or deletion must preserve the entire saved configuration")
        }
    }

    static func main() async throws {
        TranslationSettings.installSecretStoreForTesting(InMemoryTranslationSecretStore())
        try assertFailedSecretWritePreservesConfiguration()
        URLProtocol.registerClass(MockOpenAIProtocol.self)
        defer { URLProtocol.unregisterClass(MockOpenAIProtocol.self) }

        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions"
        )
        try await assertXiaomiMiMoUsesDirectStructuredTranslation()
        try await assertDeepSeekUsesNonThinkingPlainTranslation()
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1/",
            expectedPath: "/v1/chat/completions"
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1/chat/completions",
            expectedPath: "/v1/chat/completions"
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: "1. 你好\n2. 世界"
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: "0: 你好\n1: 世界"
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"["你好","世界"]"#
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"{"translations":["你好","世界"]}"#
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"{"target_language":"zh-Hans","texts":["独立分析人工智能技术；」「了解人工智能领域的现状。"],"source_language":"en"}"#,
            input: ["Independent analysis of AI technology", "Understand the state of the AI field"],
            expected: ["独立分析人工智能技术；", "了解人工智能领域的现状。"]
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"{"0":"你好","1":"世界"}"#
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"[{"index":0,"translation":"你好"},{"index":1,"translation":"世界"}]"#
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: "```json\n[\"你好\",\"世界\"]\n```"
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: #"[ "{\"编码索引\"; \"Coding Index\"}", "代理指数" ]"#,
            input: ["Coding Index", "Agentic Index"],
            expected: ["编码索引", "代理指数"]
        )
        try await assertTranslates(
            endpoint: "https://shotlens-test.local/v1",
            expectedPath: "/v1/chat/completions",
            assistantContent: "你好\n世界"
        )
        try await assertSingleBlockPlainTextParses()
        try await assertSingleBlockExplanationParses()
        try await assertSingleBlockProtocolNoiseIsFiltered()
        try await assertSingleBlockControlTokensAreFiltered()
        try await assertSingleBlockHTTPHeadersAreFiltered()
        try await assertUIWordsUseRemoteTranslation()
        try await assertShortEnglishWordEchoIsRetried()
        try await assertWordPromptUsesConsistentIndexedFormat()
        try await assertNonLatinEchoIsRetried()
        try await assertPunctuatedUIWordUsesRemoteTranslation()
        try await assertAmbiguousWordUsesRemoteContext()
        try await assertTextShapePrompts()
        try await assertRepeatedBatchUsesModel()
        try await assertMalformedOutputFailsAfterBoundedRetry()
        try await assertLabeledSingleTranslationExtractsChinese()
        try await assertAbbreviationUsesSurroundingContext()
        try await assertArrowOutputAvoidsRepairRequest()
        try await assertLargeSelectionUsesBoundedBatches()
        try await assertLargeSelectionUsesAtMostTwoConcurrentRequests()
        try await assertEightSemanticBlocksUseTwoConcurrentRequests()
        try await assertSevenSemanticBlocksStaySingleRequest()
        try await assertLargeSelectionReportsPartialProgress()
        try await assertRateLimitedConcurrentBatchFallsBackToSequentialRecovery()
        try await assertMalformedLargeBatchUsesOneBoundedRecovery()
        try await assertLongSemanticBlockSplitsAndReassembles()
        try await assertIndexedJSONStringsAreAlignedWithoutRepair()
        try await assertMissingIndexedItemRecoversWithSingleItemRetry()
        try await assertPartialIndexedObjectKeepsAvailableItems()
        try await assertSingleMiddleIndexedObjectKeepsItsPosition()
        try await assertNestedMetadataDoesNotDiscardTranslations()
        try await assertNestedArrayDoesNotDiscardTranslations()
        try await assertIncompleteJSONObjectKeepsIndexedTranslations()
        try await assertExistingChineseMustBePreserved()
        try await assertJapaneseKanjiMayBeTranslated()
        try await assertExistingNumbersMustBePreserved()
        try await assertURLsAndCodeMustBePreserved()
        try await assertProductIdentifierMayRemainUntranslated()
        try await assertPunctuatedIndexedJSONStaysSingleRequest()
        try await assertUntranslatedSentenceFailsAfterBoundedRetry()
        try await assertCustomSavedSettingsSurviveLoad()
        try await assertEmptySavedSettingsStayUnconfigured()
        try await assertConnectionCheckUsesChatCompletions()
        try await assertConnectionCheckAcceptsPlainTextMicroTranslation()
        try await assertConnectionCheckAcceptsMalformedTranslationContent()
        try await assertConnectionCheckRejectsHTTPError()
        try await assertConnectionCheckExplainsMissingEndpointOrModel()
        try await assertConnectionCheckMarksRateLimitTransient()
        try await assertSSEStreamingEmitsProgressiveTranslations()
        try await assertSSEUnsupportedHostFallsBackToNonStreaming()
        try await assertUnitSuffixedNumbersPassWithoutFalseRetry()
        try await assertMagnitudeLossAndSubstringNumberMatchStillRejected()
        try await assertSSESkippedZeroDoesNotShiftSlots()
        try await assertDecadeIdiomsAndAlphanumericTermsPassWithoutFalseRetry()
        try await assertChineseMagnitudesAndTraditionalChinesePass()
        try await assertShiftedSlotIsRejectedAndRecoveredIndividually()
        try await assertMultilineAndBracketedNumberedLinesParse()
        try await assertLengthTruncationSplitsRecoveryBatch()
        try await assertSingleBatchTransient429RecoversAndDowngradesConcurrency()
        try await assertStubbornBatchMissEscalatesToIsolatedPlainTextRecovery()
        try await assertAdversarialNumericAndParsingEdgeCases()
        try await assertZeroSlotLengthTruncationStillSplitsRecovery()
        try await assertTransportFailureDoesNotCascadeIntoStage2FanOut()
        try await assertAcronymsBrandsAndMixedChinesePassWithoutFalseRetry()
        try await assertShoutingUIButtonsAndUntranslatedMixedProseStillRetry()
        try await assertUnlistedProperNamePassesAfterConsistentRecovery()

        print("Translation endpoint smoke test passed.")
    }

    private static func assertWordPromptUsesConsistentIndexedFormat() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t摘要"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1", apiKey: "test-key", model: "test-model"
        ))
        _ = try await translator.translate(["abstract"], from: "en", to: "zh-Hans")
        guard let body = MockOpenAIProtocol.requestBodies.first,
              body.contains("id, one tab"), !body.contains("no explanation, numbering") else {
            throw TestFailure("Word prompt must not contradict the numbered response format")
        }
    }

    private static func assertTranslates(
        endpoint: String,
        expectedPath: String,
        assistantContent: String = "0\t你好\n1\t世界",
        input: [String] = ["Hello", "World"],
        expected: [String] = ["你好", "世界"]
    ) async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = assistantContent

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: endpoint,
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result == expected else {
            throw TestFailure("Unexpected translations for \(endpoint): \(result)")
        }

        guard MockOpenAIProtocol.requestedPaths == [expectedPath] else {
            throw TestFailure("Expected request path \(expectedPath), got \(MockOpenAIProtocol.requestedPaths)")
        }
    }

    private static func assertXiaomiMiMoUsesDirectStructuredTranslation() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"{"translations":["账户已准备就绪","选择匹配工作流程的模型"]}"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://api.xiaomimimo.com/v1",
            apiKey: "mimo-test-key",
            model: "mimo-v2.5"
        ))

        let result = try await translator.translate(
            ["Your account is ready", "Choose a model matching your workflow"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["账户已准备就绪", "选择匹配工作流程的模型"] else {
            throw TestFailure("Unexpected MiMo translations: \(result)")
        }
        let body = MockOpenAIProtocol.requestBodies.first ?? ""
        guard body.contains(#""thinking":{"type":"disabled"}"#),
              body.contains("max_completion_tokens"),
              !body.contains("response_format") else {
            throw TestFailure("Expected MiMo request to disable thinking and use numbered text: \(body)")
        }
        guard MockOpenAIProtocol.apiKeyHeaders == ["mimo-test-key"] else {
            throw TestFailure("Expected official MiMo api-key header")
        }
    }

    private static func assertDeepSeekUsesNonThinkingPlainTranslation() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t你好\n1\t世界"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://api.deepseek.com",
            apiKey: "deepseek-test-key",
            model: "deepseek-v4-flash"
        ))

        let result = try await translator.translate(["Hello", "World"], from: "en", to: "zh-Hans")
        guard result == ["你好", "世界"] else {
            throw TestFailure("Unexpected DeepSeek translations: \(result)")
        }
        let body = MockOpenAIProtocol.requestBodies.first ?? ""
        guard body.contains(#""thinking":{"type":"disabled"}"#),
              body.contains("max_tokens"),
              body.contains(#"0\tHello"#),
              !body.contains("response_format") else {
            throw TestFailure("Expected DeepSeek non-thinking numbered request: \(body)")
        }
    }

    private static func assertCustomSavedSettingsSurviveLoad() async throws {
        let defaults = UserDefaults.standard
        let originalEndpoint = defaults.object(forKey: TranslationSettings.apiEndpointKey)
        let originalKey = defaults.object(forKey: TranslationSettings.apiKeyKey)
        let originalModel = defaults.object(forKey: TranslationSettings.modelKey)
        defer {
            restore(originalEndpoint, forKey: TranslationSettings.apiEndpointKey)
            restore(originalKey, forKey: TranslationSettings.apiKeyKey)
            restore(originalModel, forKey: TranslationSettings.modelKey)
        }

        TranslationSettings(
            apiEndpoint: "https://custom.example/v1",
            apiKey: "custom-key",
            model: "custom-model"
        ).save()

        guard defaults.object(forKey: TranslationSettings.apiKeyKey) == nil else {
            throw TestFailure("API keys must not remain in UserDefaults after save")
        }

        let loaded = TranslationSettings.load()
        guard loaded.apiEndpoint == "https://custom.example/v1",
              loaded.apiKey == "custom-key",
              loaded.model == "custom-model",
              loaded.effectiveAPIEndpoint == "https://custom.example/v1",
              loaded.effectiveAPIKey == "custom-key",
              loaded.effectiveModel == "custom-model" else {
            throw TestFailure("Expected custom API settings to survive load, got \(loaded)")
        }
    }

    private static func assertEmptySavedSettingsStayUnconfigured() async throws {
        let defaults = UserDefaults.standard
        let originalEndpoint = defaults.object(forKey: TranslationSettings.apiEndpointKey)
        let originalKey = defaults.object(forKey: TranslationSettings.apiKeyKey)
        let originalModel = defaults.object(forKey: TranslationSettings.modelKey)
        defer {
            restore(originalEndpoint, forKey: TranslationSettings.apiEndpointKey)
            restore(originalKey, forKey: TranslationSettings.apiKeyKey)
            restore(originalModel, forKey: TranslationSettings.modelKey)
        }

        TranslationSettings.resetSavedConfiguration()
        let settings = TranslationSettings.load()
        guard settings.apiEndpoint.isEmpty,
              settings.apiKey.isEmpty,
              settings.model.isEmpty,
              !settings.isLLMConfigured else {
            throw TestFailure("Expected empty saved settings to remain unconfigured, got \(settings)")
        }
    }

    private static func assertConnectionCheckUsesChatCompletions() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "你好"
        MockOpenAIProtocol.chatStatusCode = 200
        MockOpenAIProtocol.modelsStatusCode = 404

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let isAvailable = await checker.isAvailable()
        guard isAvailable else {
            throw TestFailure("Expected chat-completions connection check to pass when /models is unavailable")
        }

        guard MockOpenAIProtocol.requestedPaths == ["/v1/chat/completions"] else {
            throw TestFailure("Expected connection check to use chat completions, got \(MockOpenAIProtocol.requestedPaths)")
        }
        let body = MockOpenAIProtocol.requestBodies.first ?? ""
        guard body.contains("Hello"), !body.contains("World") else {
            throw TestFailure("Expected connection check to use a single micro-translation payload, got \(body)")
        }
    }

    private static func assertConnectionCheckAcceptsPlainTextMicroTranslation() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "你好"

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let isAvailable = await checker.isAvailable()
        guard isAvailable else {
            throw TestFailure("Expected connection check to accept a single plain-text micro-translation")
        }
    }

    private static func assertConnectionCheckAcceptsMalformedTranslationContent() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "Here is the translation: 你好"

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = await checker.checkAvailability()
        guard result == .available else {
            throw TestFailure("Expected connection check to accept callable model even when content is not strict JSON, got \(result)")
        }
    }

    private static func assertConnectionCheckRejectsHTTPError() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.chatStatusCode = 401

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let report = await checker.checkReport()
        guard report.result == .unavailable,
              report.failureKind == .authenticationFailed else {
            throw TestFailure("Expected connection check to expose an authentication failure, got \(report)")
        }
    }

    private static func assertConnectionCheckMarksRateLimitTransient() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.chatStatusCode = 429

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let report = await checker.checkReport()
        guard report.result == .transientFailure,
              report.failureKind == .rateLimited else {
            throw TestFailure("Expected connection check to expose a transient rate limit, got \(report)")
        }
    }

    private static func assertConnectionCheckExplainsMissingEndpointOrModel() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.chatStatusCode = 404

        let checker = LLMConnectionChecker(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "missing-model"
        ))

        let report = await checker.checkReport()
        guard report.result == .unavailable,
              report.failureKind == .endpointOrModelNotFound else {
            throw TestFailure("Expected 404 to identify a missing endpoint or model, got \(report)")
        }
    }

    private static func assertSingleBlockPlainTextParses() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "你好"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["Hello"], from: "en", to: "zh-Hans")
        guard result == ["你好"] else {
            throw TestFailure("Expected single plain text response to parse, got \(result)")
        }
    }

    private static func assertSingleBlockExplanationParses() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "Here is the translation: 你好"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["Hello"], from: "en", to: "zh-Hans")
        guard result == ["你好"] else {
            throw TestFailure("Expected single explanation response to parse, got \(result)")
        }
    }

    private static func assertSingleBlockProtocolNoiseIsFiltered() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "data: {\"type\":\"response.start\"}\n设置\ndata: [DONE]"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["Account preferences"], from: "en", to: "zh-Hans")
        guard result == ["设置"] else {
            throw TestFailure("Expected protocol edge noise to be removed, got \(result)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected protocol cleanup without repair, got \(MockOpenAIProtocol.requestBodies.count) requests")
        }
    }

    private static func assertSingleBlockControlTokensAreFiltered() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "\u{0000}<|assistant|>设置<|end|>\u{0007}"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["Account preferences"], from: "en", to: "zh-Hans")
        guard result == ["设置"] else {
            throw TestFailure("Expected model control tokens to be removed, got \(result)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected control-token cleanup without repair, got \(MockOpenAIProtocol.requestBodies.count) requests")
        }
    }

    private static func assertSingleBlockHTTPHeadersAreFiltered() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "HTTP/1.1 200 OK\nContent-Type: text/event-stream\nX-Request-ID: demo\n\n设置"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["Account preferences"], from: "en", to: "zh-Hans")
        guard result == ["设置"] else {
            throw TestFailure("Expected HTTP response headers at the edge to be removed, got \(result)")
        }
    }

    private static func assertUIWordsUseRemoteTranslation() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t设置\n1\t取消"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1", apiKey: "test-key", model: "test-model"
        ))
        let result = try await translator.translate(["Settings", "Cancel"], from: "en", to: "zh-Hans")
        guard result == ["设置", "取消"], let body = MockOpenAIProtocol.requestBodies.first,
              body.contains("Settings"), body.contains("Cancel") else {
            throw TestFailure("All UI words must be sent to the model")
        }
    }

    private static func assertShortEnglishWordEchoIsRetried() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = ["abstract", "摘要"]

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["abstract"], from: "en", to: "zh-Hans")
        guard result == ["摘要"],
              MockOpenAIProtocol.requestBodies.count == 2,
              MockOpenAIProtocol.requestBodies[0].contains("one isolated OCR word"),
              MockOpenAIProtocol.requestBodies[1].contains("recovery attempt"),
              MockOpenAIProtocol.requestTimeouts == [15, 10] else {
            throw TestFailure("Expected an echoed isolated word to use a distinct fast recovery retry, got \(result), requests=\(MockOpenAIProtocol.requestBodies.count), timeouts=\(MockOpenAIProtocol.requestTimeouts)")
        }
    }

    private static func assertNonLatinEchoIsRetried() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = ["Открыть настройки", "打开设置"]

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["Открыть настройки"], from: "auto", to: "zh-Hans")
        guard result == ["打开设置"], MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected an echoed non-Latin phrase to receive one bounded retry, got \(result)")
        }
    }

    private static func assertAmbiguousWordUsesRemoteContext() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t释放"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translateAvailable(
            ["Release"],
            context: ["Release the mouse button to finish selecting"],
            from: "auto",
            to: "zh-Hans"
        )
        guard result.translations == ["释放"], MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected an ambiguous word to use remote context instead of the local glossary")
        }
        let body = MockOpenAIProtocol.requestBodies[0]
        guard body.contains("CONTEXT ONLY"),
              body.contains("Release the mouse button to finish selecting") else {
            throw TestFailure("Expected surrounding OCR text to be sent as non-output context")
        }
    }

    private static func assertPunctuatedUIWordUsesRemoteTranslation() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t设置："
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["Settings:"], from: "en", to: "zh-Hans")
        guard result == ["设置："], MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Punctuated UI text must not lose punctuation through the local glossary")
        }
    }

    private static func assertTextShapePrompts() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "打开设置"
        let phraseTranslator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        _ = try await phraseTranslator.translate(["Open settings"], from: "en", to: "zh-Hans")
        guard MockOpenAIProtocol.requestBodies.first?.contains("short phrases or UI labels") == true else {
            throw TestFailure("Expected a short phrase to use the phrase-specific prompt")
        }

        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"["OpenAI","ChatGPT"]"#
        let properNameTranslator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        _ = try await properNameTranslator.translate(["OpenAI", "ChatGPT"], from: "en", to: "zh-Hans")
        guard MockOpenAIProtocol.requestBodies.first?.contains("proper names or identifiers") == true else {
            throw TestFailure("Expected a proper-name group to use the identifier-preserving prompt")
        }

        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t选择最佳模型。"
        let sentenceTranslator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        _ = try await sentenceTranslator.translate(["Choose the best model."], from: "en", to: "zh-Hans")
        guard MockOpenAIProtocol.requestBodies.first?.contains("complete sentences") == true else {
            throw TestFailure("Expected a complete sentence to use the sentence-specific prompt")
        }

        MockOpenAIProtocol.reset()
        let longSource = String(repeating: "This is a long document fragment. ", count: 40)
        MockOpenAIProtocol.assistantContent = "0\t长文"
        let longTextTranslator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        _ = try await longTextTranslator.translate([longSource], from: "en", to: "zh-Hans")
        guard MockOpenAIProtocol.requestBodies.first?.contains("long document fragments") == true else {
            throw TestFailure("Expected a long text fragment to use the long-text prompt")
        }
    }

    private static func assertRepeatedBatchUsesModel() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"{"translations":["唯一缓存探针句子 7319"]}"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "cache-test-model"
        ))
        let input = ["Unique cache probe sentence 7319"]

        let first = try await translator.translate(input, from: "en", to: "zh-Hans")
        let second = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard first == ["唯一缓存探针句子 7319"], second == first else {
            throw TestFailure("Expected an exact cached translation result")
        }
        guard MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected each batch to reach the model")
        }
    }

    private static func assertMalformedOutputFailsAfterBoundedRetry() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "target=zh-Hans\noriginal_items:\n0\tAccount preferences\ninvalid output"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        do {
            _ = try await translator.translate(["Account preferences"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected malformed output to fail")
        } catch is TestFailure {
            throw TestFailure("Expected malformed output to fail")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Malformed output should receive one bounded item retry")
            }
        }
    }

    private static func assertLabeledSingleTranslationExtractsChinese() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "原文：Settings\n译文：设置"

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["Application preferences"], from: "en", to: "zh-Hans")
        guard result == ["设置"] else {
            throw TestFailure("Expected labeled single translation to extract only Chinese, got \(result)")
        }
    }

    private static func assertAbbreviationUsesSurroundingContext() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"["客户关系管理","客户关系管理系统"]"#

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(
            ["CRM", "Customer relationship management platform"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["客户关系管理", "客户关系管理系统"] else {
            throw TestFailure("Expected abbreviation translation to use surrounding OCR context, got \(result)")
        }
        let body = MockOpenAIProtocol.requestBodies.first ?? ""
        guard body.contains("Use the whole batch as context"),
              body.contains("CRM"),
              body.contains("Customer relationship management platform"),
              body.contains(#"0\tCRM"#),
              !body.contains(#"\"items\""#) else {
            throw TestFailure("Expected one contextual numbered-text request containing the abbreviation and nearby text")
        }
    }

    private static func assertArrowOutputAvoidsRepairRequest() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            "Here are the translations:\nHello => 你好\nWorld => 世界",
            #"["你好","世界"]"#
        ]

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["Hello", "World"], from: "en", to: "zh-Hans")
        guard result == ["你好", "世界"] else {
            throw TestFailure("Expected arrow-formatted output to parse locally, got \(result)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected local arrow parsing without a repair request")
        }
    }

    private static func assertLargeSelectionUsesBoundedBatches() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<48).map { _ in
            String(repeating: "Source text for bounded batch ", count: 4)
        }
        let oneBatch = (0..<24).map { "译文\($0)" }
        let expected = oneBatch + oneBatch
        MockOpenAIProtocol.assistantContentQueue = [
            String(data: try JSONSerialization.data(withJSONObject: oneBatch), encoding: .utf8)!,
            String(data: try JSONSerialization.data(withJSONObject: oneBatch), encoding: .utf8)!
        ]

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result == expected, MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected a large selection to use two bounded requests, requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertLargeSelectionUsesAtMostTwoConcurrentRequests() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<48).map { _ in "Concurrent source item with enough words" }
        let oneBatch = (0..<24).map { "并发译文\($0)" }
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: oneBatch),
            encoding: .utf8
        )!
        MockOpenAIProtocol.responseDelay = 0.05

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result.count == 48,
              MockOpenAIProtocol.maximumConcurrentRequests == 2 else {
            throw TestFailure(
                "Expected a large selection to use exactly two controlled concurrent requests, max=\(MockOpenAIProtocol.maximumConcurrentRequests)"
            )
        }
    }

    private static func assertEightSemanticBlocksUseTwoConcurrentRequests() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<8).map { _ in "Eight-block source item with enough words" }
        let oneBatch = (0..<4).map { "八块译文\($0)" }
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: oneBatch),
            encoding: .utf8
        )!
        MockOpenAIProtocol.responseDelay = 0.05

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result == ["八块译文0", "八块译文1", "八块译文2", "八块译文3", "八块译文0", "八块译文1", "八块译文2", "八块译文3"],
              MockOpenAIProtocol.requestBodies.count == 2,
              MockOpenAIProtocol.maximumConcurrentRequests == 2 else {
            throw TestFailure(
                "Expected eight semantic blocks to split into exactly two concurrent requests, requests=\(MockOpenAIProtocol.requestBodies.count), max=\(MockOpenAIProtocol.maximumConcurrentRequests)"
            )
        }
    }

    private static func assertSevenSemanticBlocksStaySingleRequest() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<7).map { "Seven-block source item \($0)" }
        let expected = (0..<7).map { "七块译文\($0)" }
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: expected),
            encoding: .utf8
        )!

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result == expected, MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure(
                "Expected seven semantic blocks to stay in one request, requests=\(MockOpenAIProtocol.requestBodies.count)"
            )
        }
    }

    @MainActor
    private static func assertLargeSelectionReportsPartialProgress() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<48).map { _ in "Progressive source item with enough words" }
        let oneBatch = (0..<24).map { "渐进译文\($0)" }
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: oneBatch),
            encoding: .utf8
        )!
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        var progressCounts: [Int] = []
        let result = try await translator.translateAvailable(
            input,
            context: [],
            from: "en",
            to: "zh-Hans",
            onProgress: { progressCounts.append($0.completedCount) }
        )
        guard result.isComplete,
              progressCounts.contains(24),
              progressCounts.allSatisfy({ $0 < 48 }) else {
            throw TestFailure("Expected a large selection to expose a partial result before completion: \(progressCounts)")
        }
    }

    private static func assertRateLimitedConcurrentBatchFallsBackToSequentialRecovery() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<48).map { _ in "Rate limited source item with enough words" }
        let oneBatch = (0..<24).map { "限流恢复译文\($0)" }
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: oneBatch),
            encoding: .utf8
        )!
        MockOpenAIProtocol.statusCodeQueue = [200, 429, 200]
        MockOpenAIProtocol.responseDelay = 0.02
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result.count == 48,
              MockOpenAIProtocol.requestBodies.count == 3,
              MockOpenAIProtocol.maximumConcurrentRequests == 2 else {
            throw TestFailure("Expected a 429 batch to recover once after two-way concurrency")
        }
    }

    private static func assertMalformedLargeBatchUsesOneBoundedRecovery() async throws {
        MockOpenAIProtocol.reset()
        let input = (0..<24).map { "Source item \($0)" }
        let expected = (0..<24).map { "译文\($0)" }
        MockOpenAIProtocol.assistantContentQueue = [
            "invalid output",
            "invalid output",
            String(data: try JSONSerialization.data(withJSONObject: expected), encoding: .utf8)!
        ]
        MockOpenAIProtocol.responseDelay = 0.05

        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(input, from: "en", to: "zh-Hans")
        guard result == expected,
              MockOpenAIProtocol.requestBodies.count == 3,
              MockOpenAIProtocol.maximumConcurrentRequests == 2 else {
            throw TestFailure(
                "Expected two malformed concurrent batches and one bounded recovery request, requests=\(MockOpenAIProtocol.requestBodies.count), max=\(MockOpenAIProtocol.maximumConcurrentRequests)"
            )
        }
    }

    private static func assertLongSemanticBlockSplitsAndReassembles() async throws {
        MockOpenAIProtocol.reset()
        let source = String(repeating: "This is a long sentence that should be split safely. ", count: 110)
        MockOpenAIProtocol.assistantContentQueue = [#"["第一段"]"#, #"["第二段"]"#]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate([source], from: "en", to: "zh-Hans")
        guard result == ["第一段第二段"],
              MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected a long semantic block to split and reassemble")
        }
        let bodies = MockOpenAIProtocol.requestBodies.joined(separator: "\n")
        guard bodies.contains(#"0\tThis is"#), bodies.contains(#"0\t"#) else {
            throw TestFailure("Expected the long semantic block to be sent as bounded numbered segments")
        }
    }

    private static func assertIndexedJSONStringsAreAlignedWithoutRepair() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"["0 产品版本更新","1 Intelligence Index v4.1","2 功能更新"]"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(
            ["Product release update", "Intelligence Index v4.1", "features updates"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["产品版本更新", "Intelligence Index v4.1", "功能更新"] else {
            throw TestFailure("Expected indexed JSON strings to align locally, got \(result)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 1,
              MockOpenAIProtocol.requestBodies[0].contains(#"0\tProduct release update"#) else {
            throw TestFailure("Expected a single numbered-text input request")
        }
    }

    private static func assertMissingIndexedItemRecoversWithSingleItemRetry() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            #"["0 个性化模型推荐器","2 探索高级计划"]"#,
            #"["探索适用于一般工作、编程和客户支持的智能助手"]"#
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
                ["Personalized model recommender", "Explore agents for general work, coding, and customer support", "Explore premium plans"],
                from: "en",
                to: "zh-Hans"
            )
        guard result == ["个性化模型推荐器", "探索适用于一般工作、编程和客户支持的智能助手", "探索高级计划"],
              MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected missing indexed item to recover with one item retry: \(result), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertPartialIndexedObjectKeepsAvailableItems() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            #"{"0":"版本更新","2":"功能说明"}"#,
            "0\t页面标题"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translateAvailable(
            ["Release update", "Page title", "Feature description"],
            from: "en",
            to: "zh-Hans"
        )
        guard result.translations[0] == "版本更新",
              result.translations[1] == "页面标题",
              result.translations[2] == "功能说明",
              result.completedCount == 3,
              result.isComplete else {
            throw TestFailure("Expected valid indexed items to survive and recover a partial response: \(result.translations)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Partial response should receive one bounded retry")
        }
    }

    private static func assertSingleMiddleIndexedObjectKeepsItsPosition() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            #"{"1":"页面标题"}"#,
            "0\t更新\n1\t说明"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translateAvailable(
            ["Release update", "Page title", "Feature description"],
            from: "en",
            to: "zh-Hans"
        )
        guard result.translations[0] == "更新",
              result.translations[1] == "页面标题",
              result.translations[2] == "说明",
              result.completedCount == 3 else {
            throw TestFailure("Expected the middle item to keep its position after retries: \(result.translations)")
        }
        guard MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Missing items should share one bounded recovery request")
        }
    }

    private static func assertNestedMetadataDoesNotDiscardTranslations() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"{"source_language":"en","items":{"3":"适用场景","0":"独立分析","2":"选择模型","1":"人工智能分析","target_language":"zh-Hans"}}"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
            ["Independent analysis", "AI analysis", "Choose a model", "Use cases"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["独立分析", "人工智能分析", "选择模型", "适用场景"] else {
            throw TestFailure("Nested metadata discarded valid translations: \(result)")
        }
    }

    private static func assertNestedArrayDoesNotDiscardTranslations() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"{"items":[{"1":"速度","0":"亮点","2":"每项任务的成本"},{"source_language":"en","target_language":"zh-Hans"}]}"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
            ["Highlights", "Speed", "Cost per Task"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["亮点", "速度", "每项任务的成本"] else {
            throw TestFailure("Nested array discarded valid translations: \(result)")
        }
    }

    private static func assertIncompleteJSONObjectKeepsIndexedTranslations() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"{"items":{"0":"模型推荐","1":"平台支持""#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
            ["Model recommendation", "Platform support"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["模型推荐", "平台支持"] else {
            throw TestFailure("Incomplete JSON lost recoverable translations: \(result)")
        }
    }

    private static func assertExistingChineseMustBePreserved() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t删除原有中文后的英语"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        do {
            _ = try await translator.translate(["保留中文 English"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected altered Chinese source text to be rejected")
        } catch is TestFailure {
            throw TestFailure("Expected altered Chinese source text to be rejected")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Chinese-preservation failure should receive one bounded retry")
            }
        }
    }

    private static func assertJapaneseKanjiMayBeTranslated() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t打开设置"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(["設定を開く"], from: "auto", to: "zh-Hans")
        guard result == ["打开设置"], MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Japanese Kanji must not be mistaken for protected source Chinese: \(result)")
        }

        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t保留中文，打开设置"
        let mixedResult = try await translator.translate(["保留中文 設定を開く"], from: "auto", to: "zh-Hans")
        guard mixedResult == ["保留中文，打开设置"] else {
            throw TestFailure("Expected genuine Chinese to remain protected next to translated Japanese")
        }

        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t打开设置"
        do {
            _ = try await translator.translate(["保留中文 設定を開く"], from: "auto", to: "zh-Hans")
            throw TestFailure("Expected mixed Japanese translation that drops genuine Chinese to fail")
        } catch is TestFailure {
            throw TestFailure("Expected mixed Japanese translation that drops genuine Chinese to fail")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Mixed Japanese/Chinese preservation failure should receive one bounded retry")
            }
        }
    }

    private static func assertExistingNumbersMustBePreserved() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t节省费用并立即开始"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        do {
            _ = try await translator.translate(["Save 30% and start with $15"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected altered numeric source text to be rejected")
        } catch is TestFailure {
            throw TestFailure("Expected altered numeric source text to be rejected")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Number-preservation failure should receive one bounded retry")
            }
        }
    }

    private static func assertURLsAndCodeMustBePreserved() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            "0\t打开文档并运行测试",
            "0\t打开 https://example.com/docs?q=1 并运行 `npm test`"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        let result = try await translator.translate(
            ["Open https://example.com/docs?q=1 and run `npm test`"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["打开 https://example.com/docs?q=1 并运行 `npm test`"],
              MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected omitted URLs and code spans to trigger one bounded retry: \(result)")
        }
    }

    private static func assertUntranslatedSentenceFailsAfterBoundedRetry() async throws {
        MockOpenAIProtocol.reset()
        let source = "Compare AI agents across capabilities, pricing, and platform support"
        MockOpenAIProtocol.assistantContent = String(
            data: try JSONSerialization.data(withJSONObject: [source]),
            encoding: .utf8
        )!
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        do {
            _ = try await translator.translate([source], from: "en", to: "zh-Hans")
            throw TestFailure("Expected untranslated sentence to fail")
        } catch is TestFailure {
            throw TestFailure("Expected untranslated sentence to fail")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Untranslated output should receive one bounded retry")
            }
        }
    }

    private static func assertProductIdentifierMayRemainUntranslated() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"["AA-Briefcase"]"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["AA-Briefcase"], from: "en", to: "zh-Hans")
        guard result == ["AA-Briefcase"], MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected product identifier to remain unchanged without failing the batch")
        }
    }

    private static func assertPunctuatedIndexedJSONStaysSingleRequest() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = #"["0. 版本更新","1: 页面标题","2、功能说明"]"#
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(["Release update", "Page title", "Feature description"], from: "en", to: "zh-Hans")
        guard result == ["版本更新", "页面标题", "功能说明"], MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected punctuated indexes to be stripped and aligned locally, got \(result)")
        }
    }

    @MainActor
    private static func assertSSEStreamingEmitsProgressiveTranslations() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.sseChunks = [
            "0\t第一行译文\n",
            "1\t第二行译文\n",
            "2\t第三行译文\n"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        var progressCounts: [Int] = []
        let result = try await translator.translateAvailable(
            ["First line text", "Second line text", "Third line text"],
            context: [],
            from: "en",
            to: "zh-Hans",
            onProgress: { progressCounts.append($0.completedCount) }
        )
        guard result.isComplete,
              result.translations == ["第一行译文", "第二行译文", "第三行译文"],
              progressCounts.contains(1),
              MockOpenAIProtocol.requestBodies.first?.contains(#""stream":true"#) == true else {
            throw TestFailure("Expected SSE streaming to emit progressive line translations, got \(result.translations), progress=\(progressCounts)")
        }
    }

    private static func assertSSEUnsupportedHostFallsBackToNonStreaming() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.statusCodeQueue = [400, 200]
        MockOpenAIProtocol.assistantContentQueue = ["", "0\t你好\n1\t世界"]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-nostream.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translateAvailable(
            ["Hello", "World"],
            context: [],
            from: "en",
            to: "zh-Hans",
            onProgress: { _ in }
        )
        guard result.isComplete,
              result.translations == ["你好", "世界"],
              MockOpenAIProtocol.requestBodies.count == 2,
              MockOpenAIProtocol.requestBodies[0].contains(#""stream":true"#),
              !MockOpenAIProtocol.requestBodies[1].contains(#""stream":true"#) else {
            throw TestFailure("Expected unsupported streaming host to fall back cleanly to non-streaming, requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertUnitSuffixedNumbersPassWithoutFalseRetry() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t第一轮在 5 秒内快 10 倍，处理 1000 项"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
            ["1st round is 10x faster in 5s across 1,000 items"],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["第一轮在 5 秒内快 10 倍，处理 1000 项"],
              MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected unit-suffixed numbers translated naturally to pass without false retry, requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertMagnitudeLossAndSubstringNumberMatchStillRejected() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "0\t共 2 项，耗时 15 秒"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        do {
            _ = try await translator.translate(["2k items in 5s"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected magnitude loss (2k -> 2) and substring match (5s -> 15) to be rejected")
        } catch is TestFailure {
            throw TestFailure("Expected magnitude loss (2k -> 2) and substring match (5s -> 15) to be rejected")
        } catch {
            guard MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Expected bounded recovery retry on number mismatch")
            }
        }
    }

    @MainActor
    private static func assertSSESkippedZeroDoesNotShiftSlots() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.sseChunks = [
            "1\t第二行译文\n",
            "2\t第三行译文\n"
        ]
        MockOpenAIProtocol.assistantContentQueue = ["", "0\t第一行译文"]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        var snapshots: [[String?]] = []
        let result = try await translator.translateAvailable(
            ["First line", "Second line", "Third line"],
            context: [],
            from: "en",
            to: "zh-Hans",
            onProgress: { snapshots.append($0.translations) }
        )
        guard snapshots.allSatisfy({ $0[0] != "第二行译文" }),
              result.translations[1] == "第二行译文",
              result.translations[2] == "第三行译文" else {
            throw TestFailure("Skipped item 0 during SSE must never shift item 1 into slot 0: snapshots=\(snapshots)")
        }
    }

    private static func assertDecadeIdiomsAndAlphanumericTermsPassWithoutFalseRetry() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = [
            "0\t你可能还记得千年虫问题。全世界都担心午夜来临电脑会失灵。",
            "1\t加密领域自20世纪90年代中期以来也有一个类似版本：Y2Q，即量子计算机能够破解非对称加密的那一天。",
            "2\t支持全天候三维渲染，准确度百分百。"
        ].joined(separator: "\n")
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "You probably remember Y2K. The world worried computers would fail at midnight.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which quantum computers break asymmetric encryption.",
            "Supports 24/7 3D rendering with 100% accuracy."
        ], from: "en", to: "zh-Hans")
        guard result.count == 3,
              result[0].contains("千年虫"),
              result[1].contains("20世纪90年代中期"),
              result[2].contains("全天候"),
              MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected Y2K, mid-1990s, 24/7, 3D, 100% natural translations to pass on first try, requests=\(MockOpenAIProtocol.requestBodies.count), result=\(result)")
        }
    }

    private static func assertChineseMagnitudesAndTraditionalChinesePass() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = [
            "0\t支持 1万 名用户、150万 次调用与 20亿 参数",
            "1\t请点击设置开启，并运行 npm test"
        ].joined(separator: "\n")
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "Supports 10k users, 1.5M calls, and 2B parameters",
            "請點擊 Settings 開啟, and run `npm test`"
        ], from: "auto", to: "zh-Hans")
        guard result.count == 2,
              MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected Chinese magnitudes, Traditional->Simplified Chinese, and code inner text to pass on first try, requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertShiftedSlotIsRejectedAndRecoveredIndividually() async throws {
        MockOpenAIProtocol.reset()
        let shiftedParagraph = "加密领域自20世纪90年代中期以来也有一个类似版本：Y2Q，即量子计算机能够破解保护大部分互联网的非对称加密的那一天。这种加密在信息于网上传输时保障其私密性，比如你的应用发送和接收的密码、支付和消息。"
        MockOpenAIProtocol.assistantContentQueue = [
            // 主批次：模型把 1+2 合并并把第 3 段前移塞进第 2 槽（ahead of time.）
            [
                "0\t你可能还记得千年虫，人们担心午夜时钟归零时电脑会失灵。",
                "1\t2000年午夜来临时几乎什么都没发生，因为工程师们提前完成了工作。",
                "2\t\(shiftedParagraph)"
            ].joined(separator: "\n"),
            // 阶段 1 恢复：精准归位 2 和 3
            [
                "0\t提前完成。",
                "1\t\(shiftedParagraph)"
            ].joined(separator: "\n")
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "You probably remember Y2K. The world worried computers would fail when the clock hit",
            "2000. Then midnight came and almost nothing happened, because engineers did the work",
            "ahead of time.",
            "Encryption has had an analogous version since the mid-1990s: Y2Q, the date at which quantum computers are able to break the asymmetric encryption that protects most of the internet."
        ], from: "en", to: "zh-Hans")
        guard result[2] == "提前完成。",
              result[3] == shiftedParagraph,
              MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected shifted paragraph in short slot to be rejected and recovered accurately: \(result)")
        }
    }

    private static func assertMultilineAndBracketedNumberedLinesParse() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "[0] 第一段前半句。\n第一段后半句续行。\n1 | 第二段译文。"
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "First sentence of paragraph one. Second sentence of paragraph one.",
            "Second paragraph text."
        ], from: "en", to: "zh-Hans")
        guard result == ["第一段前半句。第一段后半句续行。", "第二段译文。"],
              MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected bracketed/piped indexes and multiline continuations to parse locally, got \(result)")
        }
    }

    private static func assertLengthTruncationSplitsRecoveryBatch() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.finishReasonQueue = ["length", "stop", "stop"]
        MockOpenAIProtocol.assistantContentQueue = [
            "0\t第一项",
            "0\t第二项\n1\t第三项",
            "0\t第四项"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "First item text",
            "Second item text",
            "Third item text",
            "Fourth item text"
        ], from: "en", to: "zh-Hans")
        guard result == ["第一项", "第二项", "第三项", "第四项"],
              MockOpenAIProtocol.requestBodies.count == 3 else {
            throw TestFailure("Expected finish_reason=length to split recovery into smaller sub-batches, got \(result), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertSingleBatchTransient429RecoversAndDowngradesConcurrency() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.statusCodeQueue = [429, 200]
        MockOpenAIProtocol.retryAfterQueue = ["0.1", ""]
        MockOpenAIProtocol.assistantContentQueue = ["", "0\t你好"]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-ratelimit.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let singleResult = try await translator.translate(["Hello"], from: "en", to: "zh-Hans")
        guard singleResult == ["你好"], MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected single-batch transient 429 to recover automatically, got \(singleResult), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }

        // 紧接着同一域名发起 8 块请求：应因 429 冷却期自动降级为单路顺序请求（maxConcurrentRequests == 1）
        MockOpenAIProtocol.resetCountersOnly()
        let eightItems = (0..<8).map { "Rate-limited host item \($0)" }
        let eightTranslations = (0..<8).map { "\($0)\t顺序译文\($0)" }.joined(separator: "\n")
        MockOpenAIProtocol.assistantContent = eightTranslations
        MockOpenAIProtocol.responseDelay = 0.03
        let downgraded = try await translator.translate(eightItems, from: "en", to: "zh-Hans")
        guard downgraded.count == 8,
              MockOpenAIProtocol.requestBodies.count == 1,
              MockOpenAIProtocol.maximumConcurrentRequests == 1 else {
            throw TestFailure("Expected 429 cooldown to downgrade 8-item request to sequential single batch, requests=\(MockOpenAIProtocol.requestBodies.count), max=\(MockOpenAIProtocol.maximumConcurrentRequests)")
        }
    }

    private static func assertStubbornBatchMissEscalatesToIsolatedPlainTextRecovery() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            "0\t已完成的第一项",
            "unparseable batch garbage"
        ]
        MockOpenAIProtocol.responseByBodyMatcher = { body in
            if body.contains("Stubborn second item") && !body.contains("Stubborn third item") {
                return "第二项纯文本译文"
            }
            if body.contains("Stubborn third item") && !body.contains("Stubborn second item") {
                return "第三项纯文本译文"
            }
            return nil
        }
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "Completed first item",
            "Stubborn second item",
            "Stubborn third item"
        ], from: "en", to: "zh-Hans")
        guard result == ["已完成的第一项", "第二项纯文本译文", "第三项纯文本译文"],
              MockOpenAIProtocol.requestBodies.count == 4 else {
            throw TestFailure("Expected stubborn missing items to escalate to isolated plain-text recovery: \(result), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
        // 验证阶段 2 单条恢复不带 0\t 编号前缀
        let thirdBody = MockOpenAIProtocol.requestBodies[2]
        let fourthBody = MockOpenAIProtocol.requestBodies[3]
        guard !thirdBody.contains(#"0\tStubborn"#), !fourthBody.contains(#"0\tStubborn"#) else {
            throw TestFailure("Expected isolated single-item recovery payload to omit index prefix")
        }
    }

    private static func assertAdversarialNumericAndParsingEdgeCases() async throws {
        // 1. 超大数值+m 不崩溃；小写 5m 分钟/米、100M->1亿、50,000->5万 一次通过；小数/范围/括号不被误切
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = [
            "0\t时间戳 1764940800000m 已记录，5 分钟前更新，距离 500 米",
            "1\t1亿活跃用户与 5万 名开发者，耗时 0.5 秒（1-2 天交付）"
        ].joined(separator: "\n")
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let ok = try await translator.translate([
            "Timestamp 1764940800000m recorded, updated 5m ago, distance 500m",
            "100M active users and 50,000 developers, takes 0.5 seconds (1-2 days delivery)"
        ], from: "en", to: "zh-Hans")
        guard ok.count == 2, MockOpenAIProtocol.requestBodies.count == 1 else {
            throw TestFailure("Expected huge timestamp + 5m + 100M/50,000 + decimals to pass on first try, got \(ok)")
        }

        // 2. 孤立单条纯文本恢复：保留 "0.5 秒" / "1. 第一步" / 带引号正文 / "[1] “量子计算”参考" 及 JSON 包装的非中文专名
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            "0\t完成项",
            "bad batch"
        ]
        MockOpenAIProtocol.responseByBodyMatcher = { body in
            if body.contains("0.5 seconds") && !body.contains("First step") {
                return "0.5 秒内完成"
            }
            if body.contains("First step action") && !body.contains("0.5 seconds") {
                return "1. 第一步操作"
            }
            if body.contains("Click the") && !body.contains("0.5 seconds") {
                return "点击“保存”按钮以继续。"
            }
            if body.contains("Reference on") && !body.contains("0.5 seconds") {
                return "[1] “量子计算”参考"
            }
            return nil
        }
        let isolated = try await translator.translate([
            "Done item",
            "Completed in 0.5 seconds",
            "1. First step action",
            "Click the \"Save\" button to continue.",
            "[1] Reference on \"Quantum Computing\""
        ], from: "en", to: "zh-Hans")
        guard isolated == ["完成项", "0.5 秒内完成", "1. 第一步操作", "点击“保存”按钮以继续。", "[1] “量子计算”参考"] else {
            throw TestFailure("Isolated single-item recovery must not strip decimal, list prefix, or quoted prose: \(isolated)")
        }

        // 2b. 孤立单条恢复若模型返回 JSON 包装的非中文专名（如 {"0":"GitHub"}），应先解包而非返回原始 JSON
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = [
            "0\t完成项",
            "bad batch"
        ]
        MockOpenAIProtocol.responseByBodyMatcher = { body in
            if body.contains("GitHub") && !body.contains("Done item") && !body.contains("Second item") {
                return #"{"0":"GitHub"}"#
            }
            if body.contains("Second item") && !body.contains("Done item") && !body.contains("GitHub") {
                return "第二项"
            }
            return nil
        }
        let jsonWrapped = try await translator.translate([
            "Done item",
            "GitHub",
            "Second item"
        ], from: "en", to: "zh-Hans")
        guard jsonWrapped == ["完成项", "GitHub", "第二项"],
              MockOpenAIProtocol.requestBodies.count == 4 else {
            throw TestFailure("Isolated single-item recovery must unwrap JSON for non-CJK identifiers: \(jsonWrapped), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }

        // 3. 丢掉价格/百分比不能借“一个”蒙混过关；"5s" 不能被“十五秒”误放行
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "这是一个非常优惠的方案"
        do {
            _ = try await translator.translate(["Price is $999 and 50% off"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected dropped price/percentage not to pass via generic 一个")
        } catch is TestFailure {
            throw TestFailure("Expected dropped price/percentage not to pass via generic 一个")
        } catch {}

        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContent = "等待十五秒"
        do {
            _ = try await translator.translate(["Wait 5s"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected 5s not to match 十五秒")
        } catch is TestFailure {
            throw TestFailure("Expected 5s not to match 十五秒")
        } catch {}
    }

    private static func assertZeroSlotLengthTruncationStillSplitsRecovery() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.finishReasonQueue = ["length", "stop", "stop"]
        MockOpenAIProtocol.assistantContentQueue = [
            "",
            "0\t第一项\n1\t第二项",
            "0\t第三项\n1\t第四项"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate([
            "Item A text", "Item B text", "Item C text", "Item D text"
        ], from: "en", to: "zh-Hans")
        guard result == ["第一项", "第二项", "第三项", "第四项"],
              MockOpenAIProtocol.requestBodies.count == 3 else {
            throw TestFailure("Expected 0-slot finish_reason=length to split Stage 1 into 2 half batches, requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func assertTransportFailureDoesNotCascadeIntoStage2FanOut() async throws {
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.statusCodeQueue = [429, 429, 429]
        MockOpenAIProtocol.retryAfterQueue = ["0.05", "0.05", "0.05"]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-ratelimit.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        do {
            _ = try await translator.translate(["One", "Two", "Three", "Four"], from: "en", to: "zh-Hans")
            throw TestFailure("Expected persistent 429 to fail without Stage 2 fan-out")
        } catch is TestFailure {
            throw TestFailure("Expected persistent 429 to fail without Stage 2 fan-out")
        } catch {
            // 1 次主批 + 阶段 1 最多 2 次（含 1 次退避重试）= 3 次，绝不触发阶段 2 的 4×2 扇出
            guard MockOpenAIProtocol.requestBodies.count == 3 else {
                throw TestFailure("Expected 429 failure to stop at 3 bounded requests without Stage 2 fan-out, got \(MockOpenAIProtocol.requestBodies.count)")
            }
        }
    }

    private static func assertAcronymsBrandsAndMixedChinesePassWithoutFalseRetry() async throws {
        MockOpenAIProtocol.reset()
        let inputs = [
            "API",
            "HTTP/2",
            "USB-C",
            "Claude Code",
            "GitHub Actions",
            "DeepSeek API 密钥",
            "使用 ShotLens 截图",
            "user@example.com",
            "~/Library/Logs"
        ]
        let response = inputs.enumerated().map { "\($0.offset)\t\($0.element)" }.joined(separator: "\n")
        MockOpenAIProtocol.assistantContent = response
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        // 超过 8 条会触发 2 路并发，按实际请求 JSON 中的 user content 原样回传各槽位
        MockOpenAIProtocol.responseByBodyMatcher = { body in
            guard let data = body.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let messages = json["messages"] as? [[String: Any]],
                  let userContent = messages.last?["content"] as? String else {
                return response
            }
            return userContent
        }
        let result = try await translator.translate(inputs, from: "auto", to: "zh-Hans")
        guard result == inputs, MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected acronyms, brand phrases, paths, emails, and Chinese+brand labels to pass in primary pass without recovery retries, requests=\(MockOpenAIProtocol.requestBodies.count), got=\(result)")
        }
    }

    private static func assertShoutingUIButtonsAndUntranslatedMixedProseStillRetry() async throws {
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))

        // 全大写常见 UI 按钮词（如 SAVE / SETTINGS）必须仍被判为未翻译并重试
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = ["SAVE", "保存"]
        let saveResult = try await translator.translate(["SAVE"], from: "en", to: "zh-Hans")
        guard saveResult == ["保存"], MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("All-caps ordinary UI word SAVE must retry instead of passing as acronym, got=\(saveResult), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }

        // 含 UI 动词的品牌短语（Open GitHub）必须仍被判为未翻译并重试
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = ["Open GitHub", "打开 GitHub"]
        let openResult = try await translator.translate(["Open GitHub"], from: "en", to: "zh-Hans")
        guard openResult == ["打开 GitHub"], MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Action phrase 'Open GitHub' must still be translated, got=\(openResult), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }

        // 中英混排里含未翻英文正文（保留中文 English）必须仍被拒绝并重试
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.assistantContentQueue = ["保留中文 English", "保留中文 英语"]
        let mixedResult = try await translator.translate(["保留中文 English"], from: "auto", to: "zh-Hans")
        guard mixedResult == ["保留中文 英语"], MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Mixed Chinese + untranslated ordinary English word must retry, got=\(mixedResult), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }

        // 含非 ASCII 外语字母的中外混排（韩文/俄文+汉字）绝不能误判为“已是中文”直接放行
        for (mixedForeign, translated) in [
            ("韓國 경제 뉴스", "韩国经济新闻"),
            ("俄语：Привет мир", "俄语：你好世界"),
            ("中文 API 설정을 확인하세요", "中文 API 请检查设置")
        ] {
            MockOpenAIProtocol.reset()
            MockOpenAIProtocol.assistantContentQueue = [mixedForeign, translated]
            let res = try await translator.translate([mixedForeign], from: "auto", to: "zh-Hans")
            guard res == [translated], MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Mixed Han + non-ASCII foreign '\(mixedForeign)' must retry instead of passing verbatim, got=\(res), requests=\(MockOpenAIProtocol.requestBodies.count)")
            }
        }

        // 5 字母全大写 UI 词、带标点全大写 UI 词、多词全大写短语与含品牌/缩写的可翻译 UI/报错短语必须仍重试
        for (source, translated) in [
            ("CLOSE", "关闭"),
            ("ERROR", "错误"),
            ("SAVE.", "保存。"),
            ("LOG IN", "登录"),
            ("API Key Required", "需要 API 密钥"),
            ("Export PDF", "导出 PDF"),
            ("Apple Privacy Policy", "Apple 隐私政策"),
            ("24h Weather Forecast", "24小时天气预报"),
            ("PRIVACY POLICY", "隐私政策")
        ] {
            MockOpenAIProtocol.reset()
            MockOpenAIProtocol.assistantContentQueue = [source, translated]
            let res = try await translator.translate([source], from: "en", to: "zh-Hans")
            guard res == [translated], MockOpenAIProtocol.requestBodies.count == 2 else {
                throw TestFailure("Translatable UI/error phrase '\(source)' must still retry when echoed verbatim, got=\(res), requests=\(MockOpenAIProtocol.requestBodies.count)")
            }
        }

        // Stage 1 批量恢复（因限流/截断触发，多条同时恢复）中，常见 2 词 Title-Case 标题（Dark Mode / Billing History）绝不跳过校验
        MockOpenAIProtocol.reset()
        MockOpenAIProtocol.statusCodeQueue = [502, 200, 200, 200]
        MockOpenAIProtocol.assistantContentQueue = [
            "upstream 502",
            "0\tDark Mode\n1\tBilling History",
            "深色模式",
            "账单记录"
        ]
        let stage1Res = try await translator.translate(["Dark Mode", "Billing History"], from: "en", to: "zh-Hans")
        guard stage1Res == ["深色模式", "账单记录"] else {
            throw TestFailure("Stage 1 batch recovery must not allow ordinary UI headings to pass untranslated, got=\(stage1Res)")
        }
    }

    private static func assertUnlistedProperNamePassesAfterConsistentRecovery() async throws {
        MockOpenAIProtocol.reset()
        // 未入白名单的 2 词专名（如人名 "John Carmack"）：首轮复检一次，恢复轮模型再次一致原样保留时直接放行而不导致残缺失败。
        MockOpenAIProtocol.assistantContentQueue = [
            "0\tJohn Carmack\n1\t这是一段普通说明。",
            "John Carmack"
        ]
        let translator = LLMTranslator(settings: TranslationSettings(
            apiEndpoint: "https://shotlens-test.local/v1",
            apiKey: "test-key",
            model: "test-model"
        ))
        let result = try await translator.translate(
            ["John Carmack", "This is a normal description."],
            from: "en",
            to: "zh-Hans"
        )
        guard result == ["John Carmack", "这是一段普通说明。"],
              MockOpenAIProtocol.requestBodies.count == 2 else {
            throw TestFailure("Expected unlisted Title-Case proper name consistently preserved on recovery to succeed cleanly, got=\(result), requests=\(MockOpenAIProtocol.requestBodies.count)")
        }
    }

    private static func restore(_ value: Any?, forKey key: String) {
        let defaults = UserDefaults.standard
        if let value {
            defaults.set(value, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }
}

private final class InMemoryTranslationSecretStore: TranslationSecretStore {
    private var value: String?

    func load() throws -> String? { value }
    var rejectWrites = false

    func save(_ value: String) throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        self.value = value
    }

    func clear() throws {
        if rejectWrites { throw CocoaError(.fileWriteNoPermission) }
        value = nil
    }
}

private final class MockOpenAIProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var hosts: [String] = []
    private static var paths: [String] = []
    private static var authorizations: [String] = []
    private static var apiKeys: [String] = []
    private static var bodies: [String] = []
    private static var timeouts: [TimeInterval] = []
    private static var activeRequests = 0
    private static var maxConcurrentRequests = 0
    static var assistantContent = "0\t你好\n1\t世界"
    static var assistantContentQueue: [String] = []
    static var responseByBodyMatcher: ((String) -> String?)?
    static var sseChunks: [String] = []
    static var chatStatusCode = 200
    static var modelsStatusCode = 200
    static var statusCodeQueue: [Int] = []
    static var finishReasonQueue: [String] = []
    static var retryAfterQueue: [String] = []
    static var responseDelay: TimeInterval = 0

    static var requestedHosts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return hosts
    }

    static var requestedPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return paths
    }

    static var authorizationHeaders: [String] {
        lock.lock()
        defer { lock.unlock() }
        return authorizations
    }

    static var apiKeyHeaders: [String] {
        lock.lock()
        defer { lock.unlock() }
        return apiKeys
    }

    static var requestBodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return bodies
    }

    static var requestTimeouts: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return timeouts
    }

    static var maximumConcurrentRequests: Int {
        lock.lock()
        defer { lock.unlock() }
        return maxConcurrentRequests
    }

    static func reset() {
        LLMTranslator.resetRuntimeCachesForTesting()
        lock.lock()
        hosts = []
        paths = []
        authorizations = []
        apiKeys = []
        bodies = []
        timeouts = []
        activeRequests = 0
        maxConcurrentRequests = 0
        assistantContent = "0\t你好\n1\t世界"
        assistantContentQueue = []
        responseByBodyMatcher = nil
        sseChunks = []
        chatStatusCode = 200
        modelsStatusCode = 200
        statusCodeQueue = []
        finishReasonQueue = []
        retryAfterQueue = []
        responseDelay = 0
        lock.unlock()
    }

    static func resetCountersOnly() {
        lock.lock()
        hosts = []
        paths = []
        authorizations = []
        apiKeys = []
        bodies = []
        timeouts = []
        activeRequests = 0
        maxConcurrentRequests = 0
        assistantContentQueue = []
        sseChunks = []
        statusCodeQueue = []
        finishReasonQueue = []
        retryAfterQueue = []
        responseDelay = 0
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "shotlens-test.local"
            || request.url?.host == "shotlens-nostream.local"
            || request.url?.host == "shotlens-ratelimit.local"
            || request.url?.host == "api.xiaomimimo.com"
            || request.url?.host == "api.deepseek.com"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let content: String
        let statusCode: Int
        let delay: TimeInterval
        let requestBody = Self.bodyString(from: request)
        let finishReason: String?
        let retryAfter: String?
        Self.lock.lock()
        if let matched = Self.responseByBodyMatcher?(requestBody) {
            content = matched
        } else if Self.assistantContentQueue.isEmpty {
            content = Self.assistantContent
        } else {
            content = Self.assistantContentQueue.removeFirst()
        }
        finishReason = Self.finishReasonQueue.isEmpty ? nil : Self.finishReasonQueue.removeFirst()
        retryAfter = Self.retryAfterQueue.isEmpty ? nil : Self.retryAfterQueue.removeFirst()
        Self.hosts.append(request.url?.host ?? "")
        Self.paths.append(path)
        Self.authorizations.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
        Self.apiKeys.append(request.value(forHTTPHeaderField: "api-key") ?? "")
        Self.bodies.append(requestBody)
        Self.timeouts.append(request.timeoutInterval)
        if !Self.statusCodeQueue.isEmpty {
            statusCode = Self.statusCodeQueue.removeFirst()
        } else if path == "/v1/chat/completions" || path == "/chat/completions" {
            statusCode = Self.chatStatusCode
        } else if path == "/v1/models" {
            statusCode = Self.modelsStatusCode
        } else {
            statusCode = 404
        }
        delay = Self.responseDelay
        Self.activeRequests += 1
        Self.maxConcurrentRequests = max(Self.maxConcurrentRequests, Self.activeRequests)
        Self.lock.unlock()

        let chunks: [String]
        Self.lock.lock()
        chunks = Self.sseChunks
        Self.lock.unlock()

        if statusCode == 200, !chunks.isEmpty {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "text/event-stream; charset=utf-8"]
            )!
            let finishSSE = { [self] in
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                for chunk in chunks {
                    let eventObj: [String: Any] = [
                        "choices": [["delta": ["content": chunk]]]
                    ]
                    let json = String(data: try! JSONSerialization.data(withJSONObject: eventObj), encoding: .utf8)!
                    let frame = "data: \(json)\n\n"
                    client?.urlProtocol(self, didLoad: Data(frame.utf8))
                }
                client?.urlProtocol(self, didLoad: Data("data: [DONE]\n\n".utf8))
                client?.urlProtocolDidFinishLoading(self)
                Self.lock.lock()
                Self.activeRequests -= 1
                Self.lock.unlock()
            }
            if delay > 0 {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: finishSSE)
            } else {
                finishSSE()
            }
            return
        }

        var choiceObj: [String: Any] = [
            "message": [
                "content": content
            ]
        ]
        if let finishReason {
            choiceObj["finish_reason"] = finishReason
        }
        let body: String = statusCode == 200
            ? try! String(data: JSONSerialization.data(withJSONObject: [
                "choices": [choiceObj]
            ]), encoding: .utf8)!
            : #"{"error":{"message":"not found"}}"#

        var headers = ["Content-Type": "application/json"]
        if let retryAfter, !retryAfter.isEmpty {
            headers["Retry-After"] = retryAfter
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        let finish = { [self] in
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
            Self.lock.lock()
            Self.activeRequests -= 1
            Self.lock.unlock()
        }
        if delay > 0 {
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: finish)
        } else {
            finish()
        }
    }

    override func stopLoading() {}

    private static func bodyString(from request: URLRequest) -> String {
        if let httpBody = request.httpBody {
            return String(data: httpBody, encoding: .utf8) ?? ""
        }

        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

private struct TestFailure: Error, CustomStringConvertible {
    let description: String

    init(_ description: String) {
        self.description = description
    }
}
