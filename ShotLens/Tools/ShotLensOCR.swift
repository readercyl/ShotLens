import Foundation
import CoreGraphics
import CoreImage
import ImageIO
import Vision
import Darwin

#if !SHOTLENS_OCR_TESTS
@main
#endif
struct ShotLensOCR {
    private static let nonWhitespaceRegex = try? NSRegularExpression(pattern: #"\S+"#)
    private static let iconPrefixPattern = #"^(?:(?:[•‹›≥&.,<>°/]+|LI|Ii|L|D|O)+)\s+"#
    private static let iconPrefixRegex = try? NSRegularExpression(pattern: iconPrefixPattern)
    private static let gpt4oRegex = try? NSRegularExpression(pattern: #"\bGPT-4[0O]\b"#, options: [.caseInsensitive])

    static func main() {
        if CommandLine.arguments.contains("--server") {
            runServerLoop()
            exit(0)
        }
        do {
            guard CommandLine.arguments.count >= 2 else {
                throw OCRToolError.missingImagePath
            }

            let imageURL = URL(fileURLWithPath: CommandLine.arguments[1])
            let blocks = try recognizeText(
                in: imageURL,
                allowEdgeText: CommandLine.arguments.contains("--allow-edge-text"),
                fast: CommandLine.arguments.contains("--fast")
            )
            let data = try JSONEncoder().encode(blocks)
            FileHandle.standardOutput.write(data)
            exit(0)
        } catch {
            let message = "\(error.localizedDescription)\n"
            if let data = message.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
            exit(1)
        }
    }

    private struct ServerRequest: Decodable {
        let id: Int
        let kind: String
        let shmPath: String?
        let width: Int?
        let height: Int?
        let bytesPerRow: Int?
        let byteCount: Int?
        let imagePath: String?
        let allowEdgeText: Bool?
        let fast: Bool?
    }

    private struct ServerResponse: Encodable {
        let id: Int
        let ok: Bool
        let blocks: [OCRBlockDTO]?
        let error: String?
    }

    @discardableResult
    private static func writeServerLine(_ data: Data) -> Bool {
        var line = data
        line.append(0x0A)
        return line.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: total), raw.count - total)
                if n > 0 {
                    total += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    private static func runServerLoop() {
        signal(SIGPIPE, SIG_IGN)
        guard writeServerLine(Data(#"{"ready":true}"#.utf8)) else { return }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            var shouldContinue = true
            autoreleasepool {
                guard let requestData = trimmed.data(using: .utf8),
                      let request = try? decoder.decode(ServerRequest.self, from: requestData) else {
                    if let payload = try? encoder.encode(ServerResponse(id: -1, ok: false, blocks: nil, error: "invalid_request")) {
                        shouldContinue = writeServerLine(payload)
                    }
                    return
                }

                if request.kind == "warmup" {
                    runWarmupPass()
                    if let payload = try? encoder.encode(ServerResponse(id: request.id, ok: true, blocks: [], error: nil)) {
                        shouldContinue = writeServerLine(payload)
                    }
                    return
                }

                do {
                    let allowEdgeText = request.allowEdgeText ?? true
                    let fast = request.fast ?? true
                    let blocks: [OCRBlockDTO]
                    if let shmPath = request.shmPath,
                       let width = request.width,
                       let height = request.height,
                       let bytesPerRow = request.bytesPerRow,
                       let byteCount = request.byteCount {
                        blocks = try recognizeTextFromSharedMemory(
                            shmPath: shmPath,
                            width: width,
                            height: height,
                            bytesPerRow: bytesPerRow,
                            byteCount: byteCount,
                            allowEdgeText: allowEdgeText,
                            fast: fast
                        )
                    } else if let imagePath = request.imagePath {
                        blocks = try recognizeText(
                            in: URL(fileURLWithPath: imagePath),
                            allowEdgeText: allowEdgeText,
                            fast: fast
                        )
                    } else {
                        throw OCRToolError.missingImagePath
                    }
                    if let payload = try? encoder.encode(ServerResponse(id: request.id, ok: true, blocks: blocks, error: nil)) {
                        shouldContinue = writeServerLine(payload)
                    }
                } catch {
                    if let payload = try? encoder.encode(ServerResponse(id: request.id, ok: false, blocks: nil, error: error.localizedDescription)) {
                        shouldContinue = writeServerLine(payload)
                    }
                }
            }
            if !shouldContinue { break }
        }
    }

    private static func runWarmupPass() {
        let width = 64
        let height = 32
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return }
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return }
        _ = try? recognizeTextBlocks(in: image, sourceImage: image, rawBuffer: nil, allowEdgeText: true, fast: true)
    }

    private struct RawRGBABuffer {
        let baseAddress: UnsafePointer<UInt8>
        let width: Int
        let height: Int
        let bytesPerRow: Int
    }

    private static func recognizeTextFromSharedMemory(
        shmPath: String,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        byteCount: Int,
        allowEdgeText: Bool,
        fast: Bool
    ) throws -> [OCRBlockDTO] {
        guard width > 0, height > 0, bytesPerRow >= width * 4, byteCount >= bytesPerRow * height else {
            throw OCRToolError.unreadableImage
        }
        let fd = shmPath.withCString { Darwin.open($0, O_RDONLY) }
        guard fd >= 0 else {
            throw OCRToolError.unreadableImage
        }
        defer { close(fd) }

        guard let mapped = mmap(nil, byteCount, PROT_READ, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            throw OCRToolError.unreadableImage
        }
        defer { munmap(mapped, byteCount) }

        let bytes = UnsafeRawBufferPointer(start: mapped, count: byteCount)
        let data = Data(bytes: bytes.baseAddress!, count: byteCount)
        guard let provider = CGDataProvider(data: data as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw OCRToolError.unreadableImage
        }

        let rawPtr = mapped.assumingMemoryBound(to: UInt8.self)
        let rawBuffer = RawRGBABuffer(baseAddress: rawPtr, width: width, height: height, bytesPerRow: bytesPerRow)
        return try recognizeText(in: image, rawBuffer: rawBuffer, allowEdgeText: allowEdgeText, fast: fast)
    }

    private static func recognizeText(in imageURL: URL, allowEdgeText: Bool, fast: Bool) throws -> [OCRBlockDTO] {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRToolError.unreadableImage
        }
        return try recognizeText(in: image, rawBuffer: nil, allowEdgeText: allowEdgeText, fast: fast)
    }

    private static func recognizeText(
        in image: CGImage,
        rawBuffer: RawRGBABuffer?,
        allowEdgeText: Bool,
        fast: Bool
    ) throws -> [OCRBlockDTO] {
        let originalBlocks = try recognizeTextBlocks(
            in: image,
            sourceImage: image,
            rawBuffer: rawBuffer,
            allowEdgeText: allowEdgeText,
            fast: fast
        )
        guard !fast && shouldRunEnhancedPass(primary: originalBlocks, image: image) else {
            return correctAlignedTextBounds(deduplicateSameText(removeAlignedIconPrefixes(originalBlocks)), image: image)
        }
        guard let enhanced = enhancedRecognitionImage(from: image) else {
            return correctAlignedTextBounds(deduplicateSameText(removeAlignedIconPrefixes(originalBlocks)), image: image)
        }
        let enhancedBlocks = try recognizeTextBlocks(
            in: enhanced,
            sourceImage: image,
            rawBuffer: rawBuffer,
            allowEdgeText: allowEdgeText,
            fast: false
        )
        return correctAlignedTextBounds(deduplicateSameText(removeAlignedIconPrefixes(mergeRecognitionPasses(primary: originalBlocks, supplemental: enhancedBlocks))), image: image)
    }

    static func correctAlignedTextBounds(_ blocks: [OCRBlockDTO], image: CGImage) -> [OCRBlockDTO] {
        blocks.map { block in
            let box = block.boundingBox.rect
            let peers = blocks.filter {
                let candidate = $0.boundingBox.rect
                return candidate.minX > box.minX + box.height * 0.45
                    && candidate.minX < box.maxX - box.height * 0.4
                    && min(candidate.height, box.height) / max(candidate.height, box.height) >= 0.6
            }.map { $0.boundingBox.rect.minX }.sorted()
            guard peers.count >= 3 else { return block }
            let anchor = peers[peers.count / 2]
            guard let left = separatedTextStart(in: image, box: box, expected: anchor),
                  left > box.minX, left < box.maxX - 1 else { return block }
            let corrected = CGRect(x: left, y: box.minY, width: box.maxX - left, height: box.height)
            let english = block.englishRuns.compactMap { run -> OCRRunDTO? in
                let rect = run.boundingBox.rect.intersection(corrected)
                guard !rect.isNull, rect.width >= 1 else { return nil }
                return OCRRunDTO(text: run.text, boundingBox: OCRRectDTO(rect: rect))
            }
            let selectable = block.selectableRuns.compactMap { run -> OCRSelectableRunDTO? in
                let rect = run.boundingBox.rect.intersection(corrected)
                guard !rect.isNull, rect.width >= 1 else { return nil }
                return OCRSelectableRunDTO(location: run.location, length: run.length, boundingBox: OCRRectDTO(rect: rect))
            }
            return OCRBlockDTO(text: block.text, boundingBox: OCRRectDTO(rect: corrected),
                               detectedLanguage: block.detectedLanguage, visualStyle: block.visualStyle,
                               englishRuns: english, selectableRuns: selectable)
        }
    }

    private static func separatedTextStart(in image: CGImage, box: CGRect, expected: CGFloat) -> CGFloat? {
        let region = box.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !region.isNull, region.width >= 8, region.height >= 4,
              region.width <= 4096, region.height <= 512, let crop = image.cropping(to: region) else { return nil }
        let width = Int(region.width), height = Int(region.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }
        func lum(_ x: Int, _ y: Int) -> CGFloat {
            let i = (y * width + x) * 4
            return luminance(red: pixels[i], green: pixels[i + 1], blue: pixels[i + 2])
        }
        var border: [CGFloat] = []
        for x in 0..<width { border.append(lum(x, 0)); border.append(lum(x, height - 1)) }
        guard let background = median(border) else { return nil }
        var occupied = [Bool](repeating: false, count: width)
        for x in 0..<width {
            var foreground = 0
            for y in 0..<height where abs(lum(x, y) - background) >= 0.16 { foreground += 1 }
            occupied[x] = foreground >= max(1, height / 25)
        }
        if let first = occupied.firstIndex(of: true), first >= 2,
           abs(region.minX + CGFloat(first) - expected) <= box.height * 0.55 {
            return max(box.minX, region.minX + CGFloat(first) - 1)
        }
        let minimumGap = max(3, Int(CGFloat(height) * 0.18))
        var x = 1
        while x < width - 1 {
            guard !occupied[x] else { x += 1; continue }
            let start = x
            while x < width && !occupied[x] { x += 1 }
            guard x < width, x - start >= minimumGap,
                  occupied[..<start].contains(true),
                  abs(region.minX + CGFloat(x) - expected) <= box.height * 0.55 else { continue }
            return max(box.minX, region.minX + CGFloat(x) - 1)
        }
        return nil
    }

    static func deduplicateSameText(_ blocks: [OCRBlockDTO]) -> [OCRBlockDTO] {
        var result: [OCRBlockDTO] = []
        for block in blocks {
            if let index = result.firstIndex(where: {
                $0.text == block.text && $0.boundingBox.rect.overlapRatio(with: block.boundingBox.rect) >= 0.55
            }) {
                if block.visualStyle.confidence > result[index].visualStyle.confidence {
                    result[index] = block
                }
            } else {
                result.append(block)
            }
        }
        return result
    }

    /// Only remove a one-character icon-like prefix when surrounding rows independently
    /// establish a shared text column. Without that evidence preserve the observation.
    static func removeAlignedIconPrefixes(_ blocks: [OCRBlockDTO]) -> [OCRBlockDTO] {
        let pattern = #"^(?:(?:[•‹›≥&.,<>°/]+|LI|Ii|L|D|O)+)\s+"#
        let clean = blocks.filter { $0.text.range(of: pattern, options: .regularExpression) == nil }
        return blocks.map { block in
            guard let prefix = block.text.range(of: pattern, options: .regularExpression) else { return block }
            let stripped = String(block.text[prefix.upperBound...])
            guard let firstRun = block.englishRuns.first(where: { stripped.hasPrefix($0.text) }) else { return block }
            let box = block.boundingBox.rect
            let runX = firstRun.boundingBox.rect.minX
            let peers = clean.filter {
                let p = $0.boundingBox.rect
                return p.minX > box.minX + box.height * 0.6
                    && abs(p.minX - runX) <= box.height * 0.98
            }.map { $0.boundingBox.rect.minX }.sorted()
            guard peers.count >= 3 else { return block }
            let left = peers[peers.count / 2]
            guard left < box.maxX - box.height else { return block }
            guard !stripped.isEmpty else { return block }
            let prefixLength = NSRange(block.text.startIndex..<prefix.upperBound, in: block.text).length
            let selectedRuns = block.selectableRuns.compactMap { run -> OCRSelectableRunDTO? in
                guard run.location >= prefixLength else { return nil }
                return OCRSelectableRunDTO(location: run.location - prefixLength, length: run.length, boundingBox: run.boundingBox)
            }
            return OCRBlockDTO(text: stripped,
                               boundingBox: OCRRectDTO(rect: CGRect(x: left, y: box.minY, width: box.maxX - left, height: box.height)),
                               detectedLanguage: block.detectedLanguage,
                               visualStyle: block.visualStyle,
                               englishRuns: block.englishRuns,
                               selectableRuns: selectedRuns)
        }
    }

    /// 单词和单行高置信截图直接采用原图；分散小文本仍保留增强补漏，
    /// 大面积高置信截图则跳过第二次 Vision 请求，避免面积越大等待越久。
    private static func shouldRunEnhancedPass(primary: [OCRBlockDTO], image: CGImage) -> Bool {
        guard !primary.isEmpty else { return true }
        if primary.count == 1, primary[0].visualStyle.confidence >= 0.82 {
            return false
        }

        let pixelCount = image.width * image.height
        if pixelCount <= 1_500_000 {
            return true
        }
        let averageConfidence = primary.reduce(Float.zero) {
            $0 + $1.visualStyle.confidence
        } / Float(primary.count)
        let lowConfidenceCount = primary.filter { $0.visualStyle.confidence < 0.62 }.count
        return averageConfidence < 0.80
            || Double(lowConfidenceCount) / Double(primary.count) >= 0.20
    }

    /// 原图结果优先，增强图只补回浅色漏字；只有置信度显著更高时才替换同位置结果。
    private static func mergeRecognitionPasses(
        primary: [OCRBlockDTO],
        supplemental: [OCRBlockDTO]
    ) -> [OCRBlockDTO] {
        var merged = primary
        for candidate in supplemental {
            if let index = merged.indices.first(where: {
                merged[$0].boundingBox.rect.overlapRatio(with: candidate.boundingBox.rect) >= 0.55
            }) {
                if candidate.visualStyle.confidence >= merged[index].visualStyle.confidence + 0.08 {
                    merged[index] = candidate
                }
            } else {
                merged.append(candidate)
            }
        }
        return merged.sorted {
            let tolerance = max(6, min($0.boundingBox.height, $1.boundingBox.height) * 0.35)
            if abs($0.boundingBox.y - $1.boundingBox.y) > tolerance {
                return $0.boundingBox.y < $1.boundingBox.y
            }
            return $0.boundingBox.x < $1.boundingBox.x
        }
    }

    private static var cachedFastLanguages: [String]?
    private static var cachedAccurateLanguages: [String]?

    private static func recognizeTextBlocks(
        in recognitionImage: CGImage,
        sourceImage: CGImage,
        rawBuffer: RawRGBABuffer?,
        allowEdgeText: Bool,
        fast: Bool
    ) throws -> [OCRBlockDTO] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = fast ? .fast : .accurate
        request.usesLanguageCorrection = !fast
        request.automaticallyDetectsLanguage = true
        request.minimumTextHeight = 0.004
        request.recognitionLanguages = supportedRecognitionLanguages(for: request, fast: fast)
        request.customWords = [
            "AI",
            "API",
            "OCR",
            "JSON",
            "GitHub",
            "ChatGPT",
            "GPT-4o",
            "Claude",
            "Settings",
            "Search",
            "Continue",
            "Cancel",
            "Copy",
            "Save",
            "Download",
            "Upload",
            "Updated"
        ]

        let handler = VNImageRequestHandler(cgImage: recognitionImage, options: [:])
        try handler.perform([request])

        guard let observations = request.results else {
            return []
        }

        let imageSize = CGSize(width: sourceImage.width, height: sourceImage.height)
        return observations.compactMap { observation -> OCRBlockDTO? in
            guard let candidate = bestCandidate(from: observation) else { return nil }
            return textBlock(
                from: candidate,
                observation: observation,
                image: sourceImage,
                rawBuffer: rawBuffer,
                imageSize: imageSize,
                allowEdgeText: allowEdgeText
            )
        }
    }

    private static func supportedRecognitionLanguages(for request: VNRecognizeTextRequest, fast: Bool) -> [String] {
        if fast, let cached = cachedFastLanguages { return cached }
        if !fast, let cached = cachedAccurateLanguages { return cached }
        let supported = (try? request.supportedRecognitionLanguages()) ?? ["en-US", "zh-Hans"]
        let preferred = [
            "en-US", "zh-Hans", "zh-Hant", "ja-JP", "ko-KR",
            "fr-FR", "de-DE", "es-ES", "pt-BR", "ru-RU", "it-IT"
        ]
        let preferredSupported = preferred.filter(supported.contains)
        let result = preferredSupported + supported.filter { !preferredSupported.contains($0) }
        if fast {
            cachedFastLanguages = result
        } else {
            cachedAccurateLanguages = result
        }
        return result
    }

    private static func bestCandidate(from observation: VNRecognizedTextObservation) -> VNRecognizedText? {
        observation.topCandidates(5)
            .filter { $0.string.hasMeaningfulOCRContent }
            .max { candidateScore($0) < candidateScore($1) }
    }

    private static func candidateScore(_ candidate: VNRecognizedText) -> Float {
        candidate.confidence
            + (candidate.string.containsHanCharacter ? 0.12 : 0)
            + (candidate.string.containsLatinLetter ? 0.03 : 0)
    }

    private static func textBlock(
        from candidate: VNRecognizedText,
        observation: VNRecognizedTextObservation,
        image: CGImage,
        rawBuffer: RawRGBABuffer?,
        imageSize: CGSize,
        allowEdgeText: Bool
    ) -> OCRBlockDTO? {
        let rawText = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String
        if let gpt4oRegex {
            let fullRange = NSRange(location: 0, length: (rawText as NSString).length)
            text = gpt4oRegex.stringByReplacingMatches(in: rawText, range: fullRange, withTemplate: "GPT-4o")
        } else {
            text = rawText
        }
        guard text.hasMeaningfulOCRContent else { return nil }

        let lineBoundingBox = observation.boundingBox
            .fromVisionNormalized(to: imageSize)
            .intersection(CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height))
        guard !lineBoundingBox.isNull,
              lineBoundingBox.width >= 1,
              lineBoundingBox.height >= 1,
              allowEdgeText || lineBoundingBox.isSafelyInside(imageSize: imageSize) else {
            return nil
        }

        let ranges = englishRanges(in: text)
        let rawRange = (candidate.string as NSString).range(of: rawText)
        var selectableRuns: [OCRSelectableRunDTO] = []
        if rawRange.location != NSNotFound {
            // Treat each non-whitespace token as a unit, so identifiers such as
            // URLs and hyphenated words cannot be accidentally selected in pieces.
            for match in nonWhitespaceRegex?.matches(in: rawText, range: NSRange(location: 0, length: (rawText as NSString).length)) ?? [] {
                guard let tokenRange = Range(match.range, in: rawText) else { continue }
                let token = String(rawText[tokenRange])
                let hasEastAsianScript = token.unicodeScalars.contains {
                    (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value)
                }
                var tokenRanges: [NSRange] = []
                if hasEastAsianScript {
                    token.enumerateSubstrings(in: token.startIndex..<token.endIndex, options: [.byWords, .substringNotRequired]) { _, range, _, _ in
                        let local = NSRange(range, in: token)
                        tokenRanges.append(NSRange(location: match.range.location + local.location, length: local.length))
                    }
                }
                if tokenRanges.isEmpty { tokenRanges = [match.range] }
                for tokenRange in tokenRanges {
                    let candidateRange = NSRange(location: rawRange.location + tokenRange.location, length: tokenRange.length)
                    guard let range = Range(candidateRange, in: candidate.string),
                          let observation = try? candidate.boundingBox(for: range) else { continue }
                    let rect = observation.boundingBox.fromVisionNormalized(to: imageSize)
                    guard rect.width >= 1, rect.height >= 1 else { continue }
                    selectableRuns.append(OCRSelectableRunDTO(location: tokenRange.location, length: tokenRange.length,
                                                             boundingBox: OCRRectDTO(rect: rect)))
                }
            }
        }
        let englishRuns = ranges.compactMap { range -> OCRRunDTO? in
            let rawRun = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
            let run = rawRun
            guard run.containsLatinLetter else { return nil }
            if run.count == 1, !run.first!.isNumber, ranges.count > 1 {
                // 混合语言截图中，Vision 偶尔会把单个汉字误报成 X/#/I；
                // 独立单字不作为英文翻译目标。
                return nil
            }
            guard let normalizedRange = text.range(of: run, range: range),
                  let runBox = try? candidate.boundingBox(for: normalizedRange) else {
                return nil
            }
            let boundingBox = runBox.boundingBox
                .fromVisionNormalized(to: imageSize)
                .intersection(CGRect(x: 0, y: 0, width: imageSize.width, height: imageSize.height))
            guard !boundingBox.isNull,
                  boundingBox.width >= 1,
                  boundingBox.height >= 1 else {
                return nil
            }
            return OCRRunDTO(
                text: run,
                boundingBox: OCRRectDTO(rect: boundingBox)
            )
        }

        return OCRBlockDTO(
            text: text,
            boundingBox: OCRRectDTO(rect: lineBoundingBox),
            detectedLanguage: text.containsHanCharacter ? "mixed" : (text.containsLatinLetter ? "en" : "und"),
            visualStyle: estimateVisualStyle(
                in: image,
                rawBuffer: rawBuffer,
                boundingBox: lineBoundingBox,
                confidence: candidate.confidence
            ),
            englishRuns: englishRuns,
            selectableRuns: selectableRuns
        )
    }

    private static func englishRanges(in text: String) -> [Range<String.Index>] {
        let characters = Array(text)
        var ranges: [(Int, Int)] = []
        var start: Int?
        var end = 0

        func flush() {
            guard let start, end > start else { return }
            ranges.append((start, end))
        }

        for index in characters.indices {
            let character = characters[index]
            if character.isLatinLetter {
                if start == nil { start = index }
                end = index + 1
                continue
            }

            if start != nil, character.isNumber || "-_.,;:!?='&%+()[]#~".contains(character) {
                end = index + 1
                continue
            }

            flush()
            start = nil
            end = index + 1
        }
        flush()

        return ranges.compactMap { start, end in
            guard start < end else { return nil }
            let lower = text.index(text.startIndex, offsetBy: start)
            let upper = text.index(text.startIndex, offsetBy: end)
            let range = lower..<upper
            return String(text[range]).containsLatinLetter ? range : nil
        }
    }

    /// 轻量提高低对比度浅色字的边缘，不改变尺寸，因此坐标仍可直接映射回原截图。
    private static func enhancedRecognitionImage(from image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        guard let colorControls = CIFilter(name: "CIColorControls"),
              let sharpen = CIFilter(name: "CISharpenLuminance") else {
            return nil
        }
        colorControls.setValue(input, forKey: kCIInputImageKey)
        colorControls.setValue(0, forKey: kCIInputSaturationKey)
        colorControls.setValue(1.35, forKey: kCIInputContrastKey)
        guard let contrasted = colorControls.outputImage else { return nil }

        sharpen.setValue(contrasted, forKey: kCIInputImageKey)
        sharpen.setValue(0.35, forKey: kCIInputSharpnessKey)
        guard let output = sharpen.outputImage else { return nil }
        return CIContext(options: [.cacheIntermediates: false]).createCGImage(output, from: input.extent)
    }

    private static func estimateVisualStyle(
        in image: CGImage,
        rawBuffer: RawRGBABuffer?,
        boundingBox: CGRect,
        confidence: Float
    ) -> OCRStyleDTO {
        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let sampleRect = boundingBox.integral.intersection(imageRect)
        guard !sampleRect.isNull,
              sampleRect.width >= 1,
              sampleRect.height >= 1 else {
            return OCRStyleDTO(confidence: confidence, estimatedFontSize: max(1, boundingBox.height))
        }

        let sampleWidth = min(72, max(1, Int(sampleRect.width.rounded(.up))))
        let sampleHeight = min(48, max(1, Int(sampleRect.height.rounded(.up))))
        var pixels = [UInt8](repeating: 0, count: sampleWidth * sampleHeight * 4)

        if let rawBuffer,
           Int(sampleRect.maxX) <= rawBuffer.width,
           Int(sampleRect.maxY) <= rawBuffer.height {
            let originX = Int(sampleRect.minX)
            let originY = Int(sampleRect.minY)
            let rectW = Int(sampleRect.width)
            let rectH = Int(sampleRect.height)
            let src = rawBuffer.baseAddress
            let bpr = rawBuffer.bytesPerRow
            for sy in 0..<sampleHeight {
                let py = originY + (sy * rectH) / sampleHeight
                let rowOffset = py * bpr
                for sx in 0..<sampleWidth {
                    let px = originX + (sx * rectW) / sampleWidth
                    let srcIdx = rowOffset + px * 4
                    let dstIdx = (sy * sampleWidth + sx) * 4
                    pixels[dstIdx] = src[srcIdx]
                    pixels[dstIdx + 1] = src[srcIdx + 1]
                    pixels[dstIdx + 2] = src[srcIdx + 2]
                    pixels[dstIdx + 3] = src[srcIdx + 3]
                }
            }
        } else {
            guard let crop = image.cropping(to: sampleRect) else {
                return OCRStyleDTO(confidence: confidence, estimatedFontSize: max(1, boundingBox.height))
            }
            let drewImage = pixels.withUnsafeMutableBytes { buffer -> Bool in
                guard let baseAddress = buffer.baseAddress,
                      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(
                        data: baseAddress,
                        width: sampleWidth,
                        height: sampleHeight,
                        bitsPerComponent: 8,
                        bytesPerRow: sampleWidth * 4,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else {
                    return false
                }
                context.interpolationQuality = .low
                context.draw(crop, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
                return true
            }
            guard drewImage else {
                return OCRStyleDTO(confidence: confidence, estimatedFontSize: max(1, boundingBox.height))
            }
        }

        var borderLuminance: [CGFloat] = []
        var allLuminance: [CGFloat] = []
        borderLuminance.reserveCapacity(sampleWidth * 2 + sampleHeight * 2)
        allLuminance.reserveCapacity(sampleWidth * sampleHeight)

        for y in 0..<sampleHeight {
            for x in 0..<sampleWidth {
                let index = (y * sampleWidth + x) * 4
                let alpha = pixels[index + 3]
                guard alpha > 20 else { continue }
                let luminance = Self.luminance(
                    red: pixels[index],
                    green: pixels[index + 1],
                    blue: pixels[index + 2]
                )
                allLuminance.append(luminance)
                if x == 0 || y == 0 || x == sampleWidth - 1 || y == sampleHeight - 1 {
                    borderLuminance.append(luminance)
                }
            }
        }

        let backgroundLuminance = median(borderLuminance) ?? median(allLuminance) ?? 1
        var foregroundRed: CGFloat = 0
        var foregroundGreen: CGFloat = 0
        var foregroundBlue: CGFloat = 0
        var foregroundLuminance: CGFloat = 0
        var foregroundCount: CGFloat = 0

        for y in 0..<sampleHeight {
            for x in 0..<sampleWidth {
                let index = (y * sampleWidth + x) * 4
                let alpha = pixels[index + 3]
                guard alpha > 20 else { continue }
                let red = CGFloat(pixels[index]) / 255
                let green = CGFloat(pixels[index + 1]) / 255
                let blue = CGFloat(pixels[index + 2]) / 255
                let pixelLuminance = Self.luminance(red: pixels[index], green: pixels[index + 1], blue: pixels[index + 2])
                guard abs(pixelLuminance - backgroundLuminance) >= 0.16 else { continue }

                foregroundRed += red
                foregroundGreen += green
                foregroundBlue += blue
                foregroundLuminance += pixelLuminance
                foregroundCount += 1
            }
        }

        let totalPixels = CGFloat(max(1, sampleWidth * sampleHeight))
        guard foregroundCount > 0 else {
            return OCRStyleDTO(
                confidence: confidence,
                estimatedFontSize: max(1, boundingBox.height),
                foregroundRed: backgroundLuminance,
                foregroundGreen: backgroundLuminance,
                foregroundBlue: backgroundLuminance,
                foregroundLuminance: backgroundLuminance,
                strokeDensity: 0
            )
        }

        return OCRStyleDTO(
            confidence: confidence,
            estimatedFontSize: max(1, boundingBox.height),
            foregroundRed: foregroundRed / foregroundCount,
            foregroundGreen: foregroundGreen / foregroundCount,
            foregroundBlue: foregroundBlue / foregroundCount,
            foregroundLuminance: foregroundLuminance / foregroundCount,
            strokeDensity: min(1, foregroundCount / totalPixels)
        )
    }

    private static func luminance(red: UInt8, green: UInt8, blue: UInt8) -> CGFloat {
        let r = CGFloat(red) / 255
        let g = CGFloat(green) / 255
        let b = CGFloat(blue) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    private static func median(_ values: [CGFloat]) -> CGFloat? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }

}

struct OCRBlockDTO: Encodable {
    let text: String
    let boundingBox: OCRRectDTO
    let detectedLanguage: String
    let visualStyle: OCRStyleDTO
    let englishRuns: [OCRRunDTO]
    let selectableRuns: [OCRSelectableRunDTO]
}

struct OCRSelectableRunDTO: Encodable {
    let location: Int
    let length: Int
    let boundingBox: OCRRectDTO
}

struct OCRRunDTO: Encodable {
    let text: String
    let boundingBox: OCRRectDTO
}

struct OCRStyleDTO: Encodable {
    let confidence: Float
    let estimatedFontSize: CGFloat
    let foregroundRed: CGFloat
    let foregroundGreen: CGFloat
    let foregroundBlue: CGFloat
    let foregroundLuminance: CGFloat
    let strokeDensity: CGFloat

    init(
        confidence: Float,
        estimatedFontSize: CGFloat,
        foregroundRed: CGFloat = 0,
        foregroundGreen: CGFloat = 0,
        foregroundBlue: CGFloat = 0,
        foregroundLuminance: CGFloat = -1,
        strokeDensity: CGFloat = 0
    ) {
        self.confidence = confidence
        self.estimatedFontSize = estimatedFontSize
        self.foregroundRed = foregroundRed
        self.foregroundGreen = foregroundGreen
        self.foregroundBlue = foregroundBlue
        self.foregroundLuminance = foregroundLuminance
        self.strokeDensity = strokeDensity
    }
}

struct OCRRectDTO: Encodable {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat

    init(rect: CGRect) {
        x = rect.origin.x
        y = rect.origin.y
        width = rect.width
        height = rect.height
    }

    var rect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

private enum OCRToolError: LocalizedError {
    case missingImagePath
    case unreadableImage

    var errorDescription: String? {
        switch self {
        case .missingImagePath:
            return "缺少图片路径"
        case .unreadableImage:
            return "无法读取截图图片"
        }
    }
}

private extension CGRect {
    func overlapRatio(with other: CGRect) -> CGFloat {
        let intersection = intersection(other)
        guard !intersection.isNull else { return 0 }
        let minimumArea = min(width * height, other.width * other.height)
        return minimumArea > 0 ? intersection.width * intersection.height / minimumArea : 0
    }

    func fromVisionNormalized(to imageSize: CGSize) -> CGRect {
        let pixelX = origin.x * imageSize.width
        let pixelY = (1.0 - origin.y - size.height) * imageSize.height
        let pixelWidth = size.width * imageSize.width
        let pixelHeight = size.height * imageSize.height
        return CGRect(x: pixelX, y: pixelY, width: pixelWidth, height: pixelHeight)
    }

    func isSafelyInside(imageSize: CGSize) -> Bool {
        let edgeMargin = max(1, min(imageSize.width, imageSize.height) * 0.002)
        return minX > edgeMargin
            && minY > edgeMargin
            && maxX < imageSize.width - edgeMargin
            && maxY < imageSize.height - edgeMargin
    }
}

private extension String {
    var containsLatinLetter: Bool {
        unicodeScalars.contains { scalar in
            (65...90).contains(Int(scalar.value))
                || (97...122).contains(Int(scalar.value))
                || (0x00C0...0x024F).contains(Int(scalar.value))
        }
    }

    var containsHanCharacter: Bool {
        unicodeScalars.contains { scalar in
            (0x3400...0x4DBF).contains(Int(scalar.value))
                || (0x4E00...0x9FFF).contains(Int(scalar.value))
                || (0xF900...0xFAFF).contains(Int(scalar.value))
        }
    }

    var hasMeaningfulOCRContent: Bool {
        unicodeScalars.contains(where: { CharacterSet.letters.contains($0) })
            || containsHanCharacter
            || unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) })
    }
}

private extension Character {
    var isLatinLetter: Bool {
        unicodeScalars.contains { scalar in
            (65...90).contains(Int(scalar.value))
                || (97...122).contains(Int(scalar.value))
                || (0x00C0...0x024F).contains(Int(scalar.value))
        }
    }
}
