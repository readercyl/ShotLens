import AppKit
import CoreGraphics
import CoreVideo
import ImageIO
import ScreenCaptureKit

struct CapturedScreenshot {
    let image: CGImage
    /// The exact screen-space bounds represented by the integer pixel crop.
    let screenRect: CGRect
    /// OCR helper 需要文件路径；只用于显示或剪贴板的裁剪不会落盘。
    let fileURL: URL?
    /// 用户实际框选区域在裁剪图中的像素坐标。OCR 可使用外围上下文，
    /// 但最终只接纳与该区域相交的文字。
    let userSelectionRectInImage: CGRect
}

struct FrozenScreenshot {
    /// 框选完成前只保留内存图像，避免编码未使用的临时 PNG。
    let image: CGImage
    let screenRect: CGRect
}

/// 截图工具。ShotLens 负责全屏蒙版和选区交互；这里在进程内捕获当前屏幕。
struct ScreenshotCapture {
    func hasScreenCaptureAccess() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    func capture(selection rect: CGRect) async throws -> CapturedScreenshot? {
        guard let frozenSnapshot = try await captureFrozenDisplay() else {
            return nil
        }
        return try crop(frozenSnapshot: frozenSnapshot, selection: rect)
    }

    func captureFrozenDisplay(containing mouseLocation: CGPoint = NSEvent.mouseLocation) async throws -> FrozenScreenshot? {
        guard let screen = screen(containing: mouseLocation) else {
            return nil
        }
        let (image, method) = try await captureDisplayImage(for: screen)
        ShotLensLogger.event(
            "capture_display_resolved",
            stage: "capture",
            outcome: "success",
            fields: [
                "capture_method": method,
                "image_width": String(image.width),
                "image_height": String(image.height)
            ]
        )

        return FrozenScreenshot(
            image: image,
            screenRect: screen.frame
        )
    }

    static func prewarmDisplayCacheIfAuthorized() {
        guard CGPreflightScreenCaptureAccess() else { return }
        if #available(macOS 26.0, *) {
            // macOS 26+ uses direct captureScreenshot(rect:configuration:), no SCShareableContent prewarm needed.
            return
        }
        Task.detached(priority: .utility) {
            _ = try? await DisplayCaptureFilterCache.shared.refreshDisplays()
        }
    }

    func crop(
        frozenSnapshot: FrozenScreenshot,
        selection rect: CGRect,
        userSelection: CGRect? = nil,
        writesPNG: Bool = true,
        normalizesImage: Bool = true
    ) throws -> CapturedScreenshot? {
        let scaleX = CGFloat(frozenSnapshot.image.width) / max(frozenSnapshot.screenRect.width, 1)
        let scaleY = CGFloat(frozenSnapshot.image.height) / max(frozenSnapshot.screenRect.height, 1)
        let minX = max(0, floor((rect.minX - frozenSnapshot.screenRect.minX) * scaleX))
        let maxX = min(
            CGFloat(frozenSnapshot.image.width),
            ceil((rect.maxX - frozenSnapshot.screenRect.minX) * scaleX)
        )
        let minY = max(0, floor((frozenSnapshot.screenRect.maxY - rect.maxY) * scaleY))
        let maxY = min(
            CGFloat(frozenSnapshot.image.height),
            ceil((frozenSnapshot.screenRect.maxY - rect.minY) * scaleY)
        )

        guard maxX > minX, maxY > minY else {
            return nil
        }

        let cropRect = CGRect(
            x: minX,
            y: minY,
            width: maxX - minX,
            height: maxY - minY
        )
        guard let croppedImage = frozenSnapshot.image.cropping(to: cropRect) else {
            throw ScreenshotCaptureError.emptyImage
        }

        let finalImage: CGImage
        if normalizesImage || writesPNG {
            finalImage = normalizedCopy(of: croppedImage) ?? croppedImage
        } else {
            finalImage = croppedImage
        }
        let outputURL: URL?
        if writesPNG {
            let url = temporaryPNGURL()
            try writePNG(finalImage, to: url)
            outputURL = url
        } else {
            outputURL = nil
        }
        let selectedRect = userSelection ?? rect
        let userRectInImage = CGRect(
            x: (selectedRect.minX - frozenSnapshot.screenRect.minX) * scaleX - minX,
            y: (frozenSnapshot.screenRect.maxY - selectedRect.maxY) * scaleY - minY,
            width: selectedRect.width * scaleX,
            height: selectedRect.height * scaleY
        ).intersection(CGRect(x: 0, y: 0, width: cropRect.width, height: cropRect.height))

        return CapturedScreenshot(
            image: finalImage,
            screenRect: CGRect(x: frozenSnapshot.screenRect.minX + minX / scaleX,
                               y: frozenSnapshot.screenRect.maxY - maxY / scaleY,
                               width: cropRect.width / scaleX, height: cropRect.height / scaleY),
            fileURL: outputURL,
            userSelectionRectInImage: userRectInImage
        )
    }

    private func temporaryPNGURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("ShotLens-\(UUID().uuidString)")
            .appendingPathExtension("png")
    }

    private func captureDisplayImage(for screen: NSScreen) async throws -> (CGImage, String) {
        guard let displayID = displayID(for: screen) else {
            throw ScreenshotCaptureError.emptyImage
        }

        if #available(macOS 26.0, *) {
            if let image = try? await captureDisplayRectMacOS26(displayID: displayID, screen: screen) {
                return (image, "sc_rect")
            }
        }

        if let cachedFilter = await DisplayCaptureFilterCache.shared.cachedFilter(for: displayID) {
            do {
                let image = try await captureWithFilter(cachedFilter, screen: screen)
                return (image, "sc_cached_filter")
            } catch {
                await DisplayCaptureFilterCache.shared.invalidate()
            }
        }

        let freshFilter = try await DisplayCaptureFilterCache.shared.freshFilter(for: displayID)
        let image = try await captureWithFilter(freshFilter, screen: screen)
        return (image, "sc_fresh_filter")
    }

    @available(macOS 26.0, *)
    private func captureDisplayRectMacOS26(displayID: CGDirectDisplayID, screen: NSScreen) async throws -> CGImage {
        let bounds = CGDisplayBounds(displayID)
        let scale = max(screen.backingScaleFactor, 1.0)
        let configuration = SCScreenshotConfiguration()
        configuration.width = max(1, Int(ceil(bounds.width * scale)))
        configuration.height = max(1, Int(ceil(bounds.height * scale)))
        configuration.showsCursor = false
        configuration.dynamicRange = .sdr
        configuration.displayIntent = .local

        let output: SCScreenshotOutput = try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureScreenshot(rect: bounds, configuration: configuration) { output, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let output else {
                    continuation.resume(throwing: ScreenshotCaptureError.emptyImage)
                    return
                }
                continuation.resume(returning: output)
            }
        }
        guard let image = output.sdrImage else {
            throw ScreenshotCaptureError.emptyImage
        }
        return image
    }

    private func captureWithFilter(_ filter: SCContentFilter, screen: NSScreen) async throws -> CGImage {
        let displayScale = max(CGFloat(filter.pointPixelScale), screen.backingScaleFactor, 1.0)
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(ceil(filter.contentRect.width * displayScale)))
        configuration.height = max(1, Int(ceil(filter.contentRect.height * displayScale)))
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = false
        configuration.capturesAudio = false
        configuration.queueDepth = 1
        configuration.captureResolution = .best

        return try await captureImage(contentFilter: filter, configuration: configuration)
    }

    private func captureImage(
        contentFilter: SCContentFilter,
        configuration: SCStreamConfiguration
    ) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(
                contentFilter: contentFilter,
                configuration: configuration
            ) { image, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }

                guard let image else {
                    continuation.resume(throwing: ScreenshotCaptureError.emptyImage)
                    return
                }

                continuation.resume(returning: image)
            }
        }
    }

    private func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        return (screen.deviceDescription[key] as? NSNumber).map { CGDirectDisplayID($0.uint32Value) }
    }

    private func screen(containing point: CGPoint) -> NSScreen? {
        NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
    }

    private func normalizedCopy(of image: CGImage) -> CGImage? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }

        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else {
            throw ScreenshotCaptureError.missingOutput(path: url.path, stderr: "无法创建 PNG 写入目标")
        }

        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ScreenshotCaptureError.missingOutput(path: url.path, stderr: "PNG 写入失败")
        }
    }
}

enum SelectionGeometry {
    /// 与 `ScreenshotCapture.crop` 保持完全一致的整屏像素裁剪矩形计算，
    /// 供全屏预 OCR 结果 1:1 精确映射回用户选区。
    static func cropPixelRect(
        for rect: CGRect,
        in frozenSnapshot: FrozenScreenshot
    ) -> CGRect? {
        let scaleX = CGFloat(frozenSnapshot.image.width) / max(frozenSnapshot.screenRect.width, 1)
        let scaleY = CGFloat(frozenSnapshot.image.height) / max(frozenSnapshot.screenRect.height, 1)
        let minX = max(0, floor((rect.minX - frozenSnapshot.screenRect.minX) * scaleX))
        let maxX = min(
            CGFloat(frozenSnapshot.image.width),
            ceil((rect.maxX - frozenSnapshot.screenRect.minX) * scaleX)
        )
        let minY = max(0, floor((frozenSnapshot.screenRect.maxY - rect.maxY) * scaleY))
        let maxY = min(
            CGFloat(frozenSnapshot.image.height),
            ceil((frozenSnapshot.screenRect.maxY - rect.minY) * scaleY)
        )
        guard maxX > minX, maxY > minY else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }

    /// 给 OCR 留出字形上下文，但保持最终归属仍由用户原始框选决定。
    static func expandedRect(for selection: CGRect, within screenRect: CGRect) -> CGRect {
        let shortestSide = min(selection.width, selection.height)
        let padding = min(24, max(8, shortestSide * 0.35))
        return selection
            .insetBy(dx: -padding, dy: -padding)
            .intersection(screenRect)
    }

    static func shouldInclude(_ candidate: CGRect, in userSelection: CGRect) -> Bool {
        guard !candidate.isNull, candidate.width > 0, candidate.height > 0 else { return false }
        return userSelection.contains(candidate)
    }

    static func isOutside(_ candidate: CGRect, selection: CGRect) -> Bool {
        candidate.intersection(selection).isNull
    }

    static func selectedBlocks(from blocks: [TextBlock], in selection: CGRect) -> [TextBlock] {
        blocks.compactMap { block in
            if shouldInclude(block.boundingBox, in: selection) { return block }
            let textLength = (block.text as NSString).length
            let validRuns = block.selectableRuns.filter {
                $0.range.location >= 0 && $0.range.location <= textLength
                    && $0.range.length > 0 && $0.range.length <= textLength - $0.range.location
            }.sorted { $0.range.location < $1.range.location }
            let included = validRuns.filter { shouldInclude($0.boundingBox, in: selection) }
            guard let first = included.first, let last = included.last else { return nil }
            let range = NSRange(location: first.range.location,
                                length: NSMaxRange(last.range) - first.range.location)
            guard let textRange = Range(range, in: block.text),
                  validRuns.filter({ NSIntersectionRange($0.range, range).length > 0 }).count == included.count else { return nil }
            let text = String(block.text[textRange])
            let box = included.dropFirst().reduce(first.boundingBox) { $0.union($1.boundingBox) }
            return TextBlock(text: text, boundingBox: box, detectedLanguage: block.detectedLanguage,
                             visualStyle: block.visualStyle,
                             englishRuns: block.englishRuns.filter { selection.contains($0.boundingBox) })
        }
    }

    /// 用于显示的截图已经按 captureRect 裁剪；显示比例必须基于该范围计算，
    /// 不能混用用户原始框选范围，否则扩展后的截图会被错误缩小。
    static func displayScale(forPixelSize pixelSize: CGSize, captureRect: CGRect) -> CGFloat {
        max(
            pixelSize.width / max(captureRect.width, 1),
            pixelSize.height / max(captureRect.height, 1),
            1.0
        )
    }

    static func mapOCRBlockToDisplay(
        _ block: TextBlock,
        userSelectionRectInOCR: CGRect,
        displayPixelSize: CGSize
    ) -> TextBlock? {
        guard userSelectionRectInOCR.width > 0,
              userSelectionRectInOCR.height > 0,
              displayPixelSize.width > 0,
              displayPixelSize.height > 0 else {
            return nil
        }

        let scaleX = displayPixelSize.width / userSelectionRectInOCR.width
        let scaleY = displayPixelSize.height / userSelectionRectInOCR.height
        let displayBounds = CGRect(origin: .zero, size: displayPixelSize)
        let mappedRect = CGRect(
            x: (block.boundingBox.minX - userSelectionRectInOCR.minX) * scaleX,
            y: (block.boundingBox.minY - userSelectionRectInOCR.minY) * scaleY,
            width: block.boundingBox.width * scaleX,
            height: block.boundingBox.height * scaleY
        ).intersection(displayBounds)
        guard !mappedRect.isNull, mappedRect.width >= 1, mappedRect.height >= 1 else {
            return nil
        }

        let mappedRuns = block.englishRuns.compactMap { run -> TextRun? in
            let mappedRunRect = CGRect(
                x: (run.boundingBox.minX - userSelectionRectInOCR.minX) * scaleX,
                y: (run.boundingBox.minY - userSelectionRectInOCR.minY) * scaleY,
                width: run.boundingBox.width * scaleX,
                height: run.boundingBox.height * scaleY
            ).intersection(displayBounds)
            guard !mappedRunRect.isNull, mappedRunRect.width >= 1, mappedRunRect.height >= 1 else {
                return nil
            }
            return TextRun(text: run.text, boundingBox: mappedRunRect)
        }

        return TextBlock(
            text: block.text,
            boundingBox: mappedRect,
            detectedLanguage: block.detectedLanguage,
            visualStyle: block.visualStyle,
            englishRuns: mappedRuns
        )
    }
}

private extension CGRect {
    var mid: CGPoint { CGPoint(x: midX, y: midY) }
}

private actor DisplayCaptureFilterCache {
    static let shared = DisplayCaptureFilterCache()

    private var filtersByDisplayID: [CGDirectDisplayID: SCContentFilter] = [:]
    private var observerInstalled = false

    private func installScreenChangeObserverIfNeeded() {
        guard !observerInstalled else { return }
        observerInstalled = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { _ in
            Task {
                await DisplayCaptureFilterCache.shared.invalidate()
            }
        }
    }

    func cachedFilter(for displayID: CGDirectDisplayID) -> SCContentFilter? {
        installScreenChangeObserverIfNeeded()
        return filtersByDisplayID[displayID]
    }

    func invalidate() {
        filtersByDisplayID.removeAll(keepingCapacity: true)
    }

    @discardableResult
    func refreshDisplays() async throws -> [CGDirectDisplayID: SCContentFilter] {
        installScreenChangeObserverIfNeeded()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var updated: [CGDirectDisplayID: SCContentFilter] = [:]
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingWindows: [])
            if #available(macOS 14.2, *) {
                filter.includeMenuBar = true
            }
            updated[display.displayID] = filter
        }
        filtersByDisplayID = updated
        return updated
    }

    func freshFilter(for displayID: CGDirectDisplayID) async throws -> SCContentFilter {
        let updated = try await refreshDisplays()
        guard let filter = updated[displayID] else {
            throw ScreenshotCaptureError.emptyImage
        }
        return filter
    }
}

private enum ScreenshotCaptureError: LocalizedError {
    case emptyImage
    case missingOutput(path: String, stderr: String)

    var errorDescription: String? {
        switch self {
        case .emptyImage:
            return "截图文件无法读取或内容为空"
        case .missingOutput(let path, let stderr):
            return stderr.isEmpty
                ? "截图成功但未生成输出文件：\(path)"
                : "截图成功但未生成输出文件：\(path)，stderr：\(stderr)"
        }
    }
}
