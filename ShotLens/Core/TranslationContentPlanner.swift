import Foundation

/// 只依据屏幕几何关系恢复视觉语义块，不猜测页面属于文章、菜单或卡片。
enum SemanticTextGrouper {
    static func merge(_ blocks: [TextBlock]) -> [TextBlock] {
        let readable = blocks.compactMap { block -> TextBlock? in
            let text = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.containsLetterOrNumber else { return nil }
            return TextBlock(
                text: text,
                boundingBox: block.boundingBox,
                detectedLanguage: block.detectedLanguage,
                visualStyle: block.visualStyle,
                englishRuns: block.englishRuns
            )
        }
        let rows = makeRows(from: readable)
        let sortedHeights = rows.map(\.boundingBox.height).filter { $0 > 0 }.sorted()
        // 仅在 3 行及以上取下中位数作为正文行高基准，避免“1 标题 + 1 正文”两行场景被标题拉高基准。
        let medianRowHeight: CGFloat = sortedHeights.count >= 3
            ? sortedHeights[(sortedHeights.count - 1) / 2]
            : 0
        var groups: [FlowGroup] = []
        for row in rows {
            if let index = groups.indices.last(where: { groups[$0].canAppend(row, medianRowHeight: medianRowHeight) }) {
                groups[index].append(row)
            } else {
                groups.append(FlowGroup(row))
            }
        }
        return groups.map(\.textBlock)
    }

    private static func makeRows(from blocks: [TextBlock]) -> [TextRow] {
        let ordered = blocks.sorted(by: readingOrder)
        var rows: [TextRow] = []
        for block in ordered {
            if let index = rows.indices.last(where: { rows[$0].canAppendOnSameLine(block) }) {
                rows[index].append(block)
            } else {
                rows.append(TextRow(block))
            }
        }
        return rows.sorted { readingOrder($0.textBlock, $1.textBlock) }
    }

    private static func readingOrder(_ lhs: TextBlock, _ rhs: TextBlock) -> Bool {
        let tolerance = max(6, min(lhs.boundingBox.height, rhs.boundingBox.height) * 0.35)
        if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > tolerance {
            return lhs.boundingBox.minY < rhs.boundingBox.minY
        }
        return lhs.boundingBox.minX < rhs.boundingBox.minX
    }
}

private struct TextRow {
    private(set) var blocks: [TextBlock]
    private(set) var boundingBox: CGRect

    init(_ block: TextBlock) {
        blocks = [block]
        boundingBox = block.boundingBox
    }

    var textBlock: TextBlock {
        let ordered = blocks.sorted { $0.boundingBox.minX < $1.boundingBox.minX }
        return TextBlock(
            text: ordered.map(\.text).joined(separator: " "),
            boundingBox: boundingBox,
            detectedLanguage: ordered.contains(where: { $0.detectedLanguage == "mixed" }) ? "mixed" : "en",
            visualStyle: ordered.first(where: { $0.visualStyle.hasReliableSignal })?.visualStyle ?? .unknown,
            englishRuns: ordered.flatMap(\.englishRuns)
        )
    }

    mutating func append(_ block: TextBlock) {
        blocks.append(block)
        boundingBox = boundingBox.union(block.boundingBox)
    }

    func canAppendOnSameLine(_ block: TextBlock) -> Bool {
        let minHeight = max(1, min(boundingBox.height, block.boundingBox.height))
        let maxHeight = max(1, max(boundingBox.height, block.boundingBox.height))
        let overlap = max(0, min(boundingBox.maxY, block.boundingBox.maxY) - max(boundingBox.minY, block.boundingBox.minY))
        let aligned = overlap / minHeight >= 0.45
            || abs(boundingBox.midY - block.boundingBox.midY) <= maxHeight * 0.35
        let horizontalGap = block.boundingBox.minX - boundingBox.maxX
        let previousText = blocks.max(by: { $0.boundingBox.maxX < $1.boundingBox.maxX })?.text ?? ""
        let continuesSentence = previousText.endsWithContinuationMarker
            || block.text.startsWithContinuationToken
        let maximumGap = continuesSentence
            ? max(18, minHeight * 1.6)
            : max(10, minHeight * 0.4)
        return aligned
            && horizontalGap >= -minHeight * 0.3
            && horizontalGap <= maximumGap
    }
}

private struct FlowGroup {
    private(set) var rows: [TextRow]
    private(set) var boundingBox: CGRect

    init(_ row: TextRow) {
        rows = [row]
        boundingBox = row.boundingBox
    }

    var textBlock: TextBlock {
        let ordered = rows.sorted { $0.boundingBox.minY < $1.boundingBox.minY }
        let blocks = ordered.map(\.textBlock)
        return TextBlock(
            text: blocks.map(\.text).joined(separator: " "),
            boundingBox: boundingBox,
            detectedLanguage: blocks.contains(where: { $0.detectedLanguage == "mixed" }) ? "mixed" : "en",
            visualStyle: blocks.first(where: { $0.visualStyle.hasReliableSignal })?.visualStyle ?? .unknown,
            englishRuns: blocks.flatMap(\.englishRuns)
        )
    }

    mutating func append(_ row: TextRow) {
        rows.append(row)
        boundingBox = boundingBox.union(row.boundingBox)
    }

    func canAppend(_ row: TextRow, medianRowHeight: CGFloat = 0) -> Bool {
        guard let previous = rows.last else { return false }
        let previousBlock = previous.textBlock
        let nextBlock = row.textBlock
        let previousRect = previous.boundingBox
        let nextRect = row.boundingBox
        let minHeight = max(1, min(previousRect.height, nextRect.height))
        let maxHeight = max(1, max(previousRect.height, nextRect.height))
        // Vision OCR 对无下伸字母（g/p/q/y）的行会紧贴裁框，导致相邻两行高度都偏矮、
        // 正常 1.4x–1.7x 行距被误算为 verticalGap/minHeight > 1.0。
        // 仅当两行都低于文档正文下中位行高且字号相近（ratio >= 0.68）时，才以中位行高作参考，绝不借此拉高标题行距上限。
        let useMedianReference = medianRowHeight > maxHeight
            && minHeight / medianRowHeight >= 0.68
        let referenceHeight = useMedianReference ? medianRowHeight : minHeight

        let nextStartsListItem = nextBlock.text.startsWithListMarker
        let continuesSentence = !nextStartsListItem && (
            nextBlock.text.startsWithLowercaseLetter
            || previousBlock.text.endsWithContinuationMarker
            || (previousBlock.text.endsMidSentenceWord && nextBlock.text.startsWithSentenceContinuation)
        )
        let minimumHeightRatio: CGFloat = continuesSentence ? 0.45 : 0.55
        guard minHeight / maxHeight >= minimumHeightRatio else {
            return false
        }
        if !continuesSentence,
           !previousBlock.visualStyle.isCompatible(with: nextBlock.visualStyle, strict: false) {
            return false
        }

        let verticalGap = nextRect.minY - previousRect.maxY
        guard verticalGap >= -minHeight * 0.35 else { return false }

        let horizontalOverlap = max(0, min(previousRect.maxX, nextRect.maxX) - max(previousRect.minX, nextRect.minX))
        let minWidth = max(1, min(previousRect.width, nextRect.width))
        let leftAligned = abs(previousRect.minX - nextRect.minX) <= max(18, referenceHeight * 1.25)
        let tightlyLeftAligned = abs(previousRect.minX - nextRect.minX) <= max(10, referenceHeight * 0.45)
        let centerAligned = abs(previousRect.midX - nextRect.midX) <= max(20, minWidth * 0.22)
        let stronglyOverlapping = horizontalOverlap / minWidth >= 0.55
        let modestIndent = nextRect.minX >= previousRect.minX
            && nextRect.minX - previousRect.minX <= referenceHeight * 2.2
        guard leftAligned || centerAligned || stronglyOverlapping || modestIndent else { return false }

        let baseGap = max(4, referenceHeight * 0.35)
        if verticalGap <= baseGap { return !nextStartsListItem }
        if continuesSentence {
            // 仅在上一行未以句末标点收尾、视觉样式一致、字号一致且严格左对齐时，
            // 对无下伸字母紧裁续句尾行放宽至 1.25x，防止跨段把小写开头新段落（如 "macOS..." / "npm..."）或代码块误并进来。
            let canUseDescenderlessContinuationBoost = tightlyLeftAligned
                && !previousBlock.text.endsWithTerminalPunctuation
                && minHeight / maxHeight >= 0.73
                && previousBlock.visualStyle.isCompatible(with: nextBlock.visualStyle, strict: false)
            let continuationGapLimit = canUseDescenderlessContinuationBoost
                ? max(12, referenceHeight * 1.25)
                : max(10, referenceHeight * 0.95)
            if verticalGap <= continuationGapLimit {
                return true
            }
        }
        // 现代网页/文档正文常见 1.4x–1.8x 行距，同一段落的换行可能以大写句首或数字开头（如 2000.）；
        // Vision OCR 对含/不含下伸字母（g/p/q/y）的同行正文紧贴裁框时高度比约 0.74–0.76，取 0.73 并在低于 0.78 时强制严格样式兼容，
        // 避免把独立 H3 标题、指标标题、列表项或短标签误并入正文。
        let heightRatio = minHeight / maxHeight
        let styleAllowsWrappedProse = heightRatio >= 0.78
            || previousBlock.visualStyle.isCompatible(with: nextBlock.visualStyle, strict: true)
        let continuesWrappedProse = !nextStartsListItem
            && tightlyLeftAligned
            && heightRatio >= 0.73
            && styleAllowsWrappedProse
            && previousBlock.text.count >= 24
            && previousRect.width >= referenceHeight * 10
            && previousRect.width >= nextRect.width * 0.75
            && verticalGap <= max(10, referenceHeight * 0.82)
        return continuesWrappedProse
    }
}

/// 每个视觉语义块作为完整上下文发送；模型负责把所有非中文自然语言翻译为中文，
/// 并保留已有中文、数字、代码与链接。
struct TranslationContentPlan {
    private struct BlockPlan {
        let original: TextBlock
        let translationIndex: Int?
    }

    let sourceTexts: [String]
    private let blockPlans: [BlockPlan]

    var shouldUseNearbyContext: Bool {
        !sourceTexts.isEmpty
            && sourceTexts.count <= 12
            && sourceTexts.reduce(0) { $0 + $1.count } <= 600
    }

    static func make(from blocks: [TextBlock]) -> TranslationContentPlan {
        var sourceTexts: [String] = []
        var blockPlans: [BlockPlan] = []
        for block in blocks {
            let source = block.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { continue }
            let index = sourceTexts.count
            sourceTexts.append(source)
            blockPlans.append(BlockPlan(original: block, translationIndex: index))
        }
        return TranslationContentPlan(sourceTexts: sourceTexts, blockPlans: blockPlans)
    }

    func applying(_ translations: [String]) -> [TranslatedBlock]? {
        applyingAvailable(translations.map(Optional.some))
    }

    func applyingAvailable(_ translations: [String?]) -> [TranslatedBlock]? {
        guard translations.count == sourceTexts.count else { return nil }
        return blockPlans.compactMap { plan in
            if let translationIndex = plan.translationIndex {
                guard let translation = translations[translationIndex] else { return nil }
                return TranslatedBlock(original: plan.original, translatedText: translation)
            }
            return TranslatedBlock(original: plan.original, translatedText: plan.original.text)
        }
    }
}

/// 从用户框选外围的少量 OCR 行提取只读语境。它们只帮助单词和短语消歧，
/// 不进入翻译结果，也不会改变用户实际框选的渲染范围。
enum TranslationContextBuilder {
    static func make(
        from blocks: [TextBlock],
        excluding sourceTexts: [String],
        maximumItems: Int = 8,
        maximumCharacters: Int = 600
    ) -> [String] {
        let excluded = Set(sourceTexts.map(\.normalizedContextKey))
        var seen = Set<String>()
        var result: [String] = []
        var characterCount = 0

        let ordered = blocks.sorted {
            if abs($0.boundingBox.minY - $1.boundingBox.minY) > 6 {
                return $0.boundingBox.minY < $1.boundingBox.minY
            }
            return $0.boundingBox.minX < $1.boundingBox.minX
        }
        for block in ordered {
            let text = block.text
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let key = text.normalizedContextKey
            guard text.containsLetterOrNumber,
                  !key.isEmpty,
                  !excluded.contains(key),
                  seen.insert(key).inserted,
                  result.count < maximumItems,
                  characterCount + text.count <= maximumCharacters else {
                continue
            }
            result.append(text)
            characterCount += text.count
        }
        return result
    }
}

private extension String {
    var normalizedContextKey: String {
        lowercased()
            .replacingOccurrences(of: #"[\s\p{P}\p{S}]+"#, with: "", options: .regularExpression)
    }

    var containsLetterOrNumber: Bool {
        unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
    }

    var containsLatinLetter: Bool {
        unicodeScalars.contains { scalar in
            (65...90).contains(Int(scalar.value))
                || (97...122).contains(Int(scalar.value))
                || (0x00C0...0x024F).contains(Int(scalar.value))
        }
    }

    var containsTranslatableLanguage: Bool {
        unicodeScalars.contains { scalar in
            guard CharacterSet.letters.contains(scalar) else { return false }
            return !((0x3400...0x4DBF).contains(Int(scalar.value))
                || (0x4E00...0x9FFF).contains(Int(scalar.value))
                || (0xF900...0xFAFF).contains(Int(scalar.value)))
        }
    }

    var latinLetterCount: Int {
        unicodeScalars.filter { scalar in
            (65...90).contains(Int(scalar.value))
                || (97...122).contains(Int(scalar.value))
                || (0x00C0...0x024F).contains(Int(scalar.value))
        }.count
    }

    var hanCharacterCount: Int {
        unicodeScalars.filter { scalar in
            (0x3400...0x4DBF).contains(Int(scalar.value))
                || (0x4E00...0x9FFF).contains(Int(scalar.value))
                || (0xF900...0xFAFF).contains(Int(scalar.value))
        }.count
    }

    var digitCount: Int {
        unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
    }

    var startsWithLowercaseLetter: Bool {
        first(where: { $0.isLetter || $0.isNumber })?.isLowercase == true
    }

    var endsMidSentenceWord: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, last.isLetter || last.isNumber else { return false }
        return trimmed.split(whereSeparator: \.isWhitespace).count >= 2
    }

    var startsWithSentenceContinuation: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return false }
        if first.isLowercase { return true }
        if "\"'“‘([（【".contains(first) {
            return trimmed.dropFirst().first(where: \.isLetter)?.isLowercase == true
        }
        return false
    }

    var startsWithListMarker: Bool {
        range(
            of: #"^\s*(?:[-*•▪▸◦‣–—]\s+|\d{1,3}\s*[.)、:：]\s+)"#,
            options: .regularExpression
        ) != nil
    }

    var startsWithContinuationToken: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return false }
        return first.isLowercase || first.isNumber || "#),.;:!?%".contains(first)
    }

    var endsWithContinuationMarker: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return false }
        return ",;:/–—-(&".contains(last)
    }

    var endsWithTerminalPunctuation: Bool {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’)]）】"))
        guard let last = trimmed.last else { return false }
        return ".!?。！？".contains(last)
    }
}
