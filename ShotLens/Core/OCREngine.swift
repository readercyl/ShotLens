import Foundation
import CoreGraphics
import ImageIO
import Darwin

struct OCRRecognition {
    let blocks: [TextBlock]
    let usedFast: Bool
    let mode: String

    init(blocks: [TextBlock], usedFast: Bool, mode: String = "process_fallback") {
        self.blocks = blocks
        self.usedFast = usedFast
        self.mode = mode
    }
}

/// OCR 客户端。真正的 Vision OCR 在 ShotLensOCR helper 进程内执行，
/// 避免 Vision/ANE 崩溃时把主 app 一起带退出。
/// 正常运行时复用常驻热态 ShotLensOCR --server（共享内存传图，零 PNG 编解码、零进程冷启）；
/// 若 helper 不支持常驻模式或异常，自动回退到单次子进程模式。
struct OCREngine {
    static func prewarmDaemon() {
        guard ProcessInfo.processInfo.environment["SHOTLENS_OCR_TEST_MODE"] == nil else { return }
        guard let helperURL = try? OCREngine().locateHelper() else { return }
        Task.detached(priority: .utility) {
            await OCRHelperDaemon.shared.prewarm(helperURL: helperURL)
        }
    }

    static func shutdownDaemon() {
        OCRHelperDaemon.shared.shutdown()
    }

    func recognize(image: CGImage) async throws -> [TextBlock] {
        try await recognizeResult(image: image).blocks
    }

    /// 供冻屏阶段后台预 OCR 使用：只走常驻热态快速识别，不写磁盘、不触发精确回退。
    func recognizeFastDirect(image: CGImage) async throws -> [TextBlock]? {
        try Task.checkCancellation()
        guard ProcessInfo.processInfo.environment["SHOTLENS_OCR_TEST_MODE"] == nil else {
            return nil
        }
        let helperURL = try locateHelper()
        return try await OCRHelperDaemon.shared.recognize(
            helperURL: helperURL,
            image: image,
            fast: true
        )
    }

    func recognizeResult(image: CGImage) async throws -> OCRRecognition {
        try Task.checkCancellation()
        let helperURL = try locateHelper()

        if ProcessInfo.processInfo.environment["SHOTLENS_OCR_TEST_MODE"] == nil {
            if let fastBlocks = try await OCRHelperDaemon.shared.recognize(
                helperURL: helperURL,
                image: image,
                fast: true
            ) {
                if Self.shouldAcceptFastResult(fastBlocks) {
                    return OCRRecognition(blocks: fastBlocks, usedFast: true, mode: "daemon_fast")
                }
                if let accurateBlocks = try await OCRHelperDaemon.shared.recognize(
                    helperURL: helperURL,
                    image: image,
                    fast: false
                ) {
                    return OCRRecognition(blocks: accurateBlocks, usedFast: false, mode: "daemon_accurate")
                }
            }
        }

        let imageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShotLens-OCR-\(UUID().uuidString)")
            .appendingPathExtension("png")
        try writePNG(image, to: imageURL)
        defer { try? FileManager.default.removeItem(at: imageURL) }
        return try await recognizeResult(imageFile: imageURL)
    }

    func recognize(imageFile url: URL) async throws -> [TextBlock] {
        try await recognizeResult(imageFile: url).blocks
    }

    private func recognizeResult(imageFile url: URL) async throws -> OCRRecognition {
        try Task.checkCancellation()
        let helperURL = try locateHelper()

        do {
            let fastBlocks = try await runHelper(helperURL: helperURL, imageURL: url, fast: true)
            if Self.shouldAcceptFastResult(fastBlocks) {
                return OCRRecognition(blocks: fastBlocks, usedFast: true, mode: "process_fast")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Fast OCR is an optimization. A failed or empty pass falls back
            // to the accurate helper below.
        }

        let accurateBlocks = try await runHelper(helperURL: helperURL, imageURL: url, fast: false)
        return OCRRecognition(blocks: accurateBlocks, usedFast: false, mode: "process_accurate")
    }

    static func shouldAcceptFastResult(_ blocks: [TextBlock]) -> Bool {
        guard !blocks.isEmpty else { return false }
        let scored = blocks.map(\.visualStyle.confidence).filter { $0 > 0 }
        guard !scored.isEmpty else { return true }
        let averageConfidence = scored.reduce(0, +) / Float(scored.count)
        let lowConfidenceRatio = Float(scored.filter { $0 < 0.45 }.count) / Float(scored.count)
        return averageConfidence >= 0.45 && lowConfidenceRatio < 0.35
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "public.png" as CFString,
            1,
            nil
        ) else {
            throw OCREngineError.imageEncodingFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw OCREngineError.imageEncodingFailed
        }
    }

    private func locateHelper() throws -> URL {
        guard let executableURL = Bundle.main.executableURL else {
            throw OCREngineError.helperMissing
        }

        let helperURL = executableURL
            .deletingLastPathComponent()
            .appendingPathComponent("ShotLensOCR")

        guard FileManager.default.isExecutableFile(atPath: helperURL.path) else {
            throw OCREngineError.helperMissing
        }

        return helperURL
    }

    private func runHelper(helperURL: URL, imageURL: URL, fast: Bool) async throws -> [TextBlock] {
        let controller = OCRProcessController()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = helperURL
            // 选区截图已由主进程扩展了 OCR 上下文；边缘文字是否属于用户选区
            // 会在主进程按原始框选区域再次过滤。
            process.arguments = [imageURL.path, "--allow-edge-text"] + (fast ? ["--fast"] : [])

            let outputCollector = OCRProcessOutputCollector()
            process.standardOutput = outputCollector.stdout
            process.standardError = outputCollector.stderr

            let resumeState = OCRProcessResumeState(continuation: continuation)
            guard controller.install(process: process, resumeState: resumeState) else { return }

            let timeout = DispatchWorkItem { [weak controller] in
                controller?.timeout()
            }

            process.terminationHandler = { [controller] finishedProcess in
                timeout.cancel()
                outputCollector.finish { outputData, _ in
                    guard finishedProcess.terminationStatus == 0 else {
                        controller.complete(.failure(OCREngineError.helperFailed(statusCode: finishedProcess.terminationStatus)))
                        return
                    }

                    do {
                        let decoded = try JSONDecoder().decode([OCRBlockDTO].self, from: outputData)
                        controller.complete(.success(decoded.map(\.textBlock)))
                    } catch {
                        controller.complete(.failure(OCREngineError.invalidHelperOutput))
                    }
                }
            }

            do {
                outputCollector.start()
                try process.run()
                outputCollector.closeWriters()
                if controller.shouldTerminateStartedProcess() {
                    process.terminate()
                    return
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + 45, execute: timeout)
            } catch {
                timeout.cancel()
                outputCollector.closeWriters()
                controller.complete(.failure(error))
            }
            }
        }, onCancel: {
            controller.cancel()
        })
    }
}

private final class OCRHelperDaemon: @unchecked Sendable {
    static let shared = OCRHelperDaemon()

    private let queue = DispatchQueue(label: "ShotLens.OCRHelperDaemon", qos: .userInitiated)
    private let shutdownLock = NSLock()
    private var liveProcess: Process?
    private var liveBufferPath: String?

    private var process: Process?
    private var helperPath: String?
    private var stdinHandle: FileHandle?
    private var stdoutHandle: FileHandle?
    private var readBuffer = Data()
    private var nextRequestID = 1
    private var shmSequence = 0
    private var unsupportedPaths = Set<String>()
    private var didWarmup = false
    private var didSweepOrphanBuffers = false

    private enum ReadLineOutcome {
        case line(Data)
        case eof
        case timeout
        case cancelled
    }

    private struct DaemonRequest: Encodable {
        let id: Int
        let kind: String
        let shmPath: String?
        let width: Int?
        let height: Int?
        let bytesPerRow: Int?
        let byteCount: Int?
        let allowEdgeText: Bool?
        let fast: Bool?
    }

    private struct DaemonReady: Decodable {
        let ready: Bool
    }

    private struct DaemonResponse: Decodable {
        let id: Int
        let ok: Bool
        let blocks: [OCRBlockDTO]?
        let error: String?
    }

    func prewarm(helperURL: URL) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { [self] in
                defer { continuation.resume() }
                sweepOrphanBuffersIfNeededLocked()
                guard ensureRunningLocked(helperURL: helperURL), !didWarmup else { return }
                let requestID = nextRequestID
                nextRequestID += 1
                let req = DaemonRequest(
                    id: requestID,
                    kind: "warmup",
                    shmPath: nil,
                    width: nil,
                    height: nil,
                    bytesPerRow: nil,
                    byteCount: nil,
                    allowEdgeText: nil,
                    fast: nil
                )
                if let resp = sendAndReceiveLocked(req, timeoutMs: 8_000, cancelFlag: nil),
                   resp.id == requestID,
                   resp.ok {
                    didWarmup = true
                } else {
                    // 预热超时或异常时必须重置子进程，防止迟到的 warmup 响应错位污染后续请求 ID。
                    tearDownLocked()
                }
            }
        }
    }

    /// 同步终止常驻子进程并清理活跃临时原始缓冲文件，确保应用退出时不留孤儿进程或敏感原始图像。
    func shutdown() {
        let (proc, bufPath): (Process?, String?) = shutdownLock.withLock {
            let pair = (liveProcess, liveBufferPath)
            liveProcess = nil
            liveBufferPath = nil
            return pair
        }
        if let bufPath {
            _ = bufPath.withCString { Darwin.unlink($0) }
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
        queue.async { [self] in
            tearDownLocked()
        }
    }

    /// 返回 `nil` 表示常驻守护进程不可用或本次异常，调用方应回退单次子进程模式。
    func recognize(helperURL: URL, image: CGImage, fast: Bool) async throws -> [TextBlock]? {
        try Task.checkCancellation()
        let cancelFlag = DaemonCancelFlag()
        let stateHolder = DaemonStateHolder()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                let state = DaemonResumeState(continuation: continuation)
                guard stateHolder.install(state: state) else {
                    state.resume(.failure(CancellationError()))
                    return
                }
                queue.async { [self] in
                    if cancelFlag.isCancelled {
                        state.resume(.failure(CancellationError()))
                        return
                    }
                    let result = recognizeSyncLocked(
                        helperURL: helperURL,
                        image: image,
                        fast: fast,
                        cancelFlag: cancelFlag
                    )
                    if cancelFlag.isCancelled {
                        state.resume(.failure(CancellationError()))
                        return
                    }
                    state.resume(.success(result))
                }
            }
        }, onCancel: {
            cancelFlag.cancel()
            stateHolder.cancel()
        })
    }

    private func recognizeSyncLocked(
        helperURL: URL,
        image: CGImage,
        fast: Bool,
        cancelFlag: DaemonCancelFlag
    ) -> [TextBlock]? {
        if unsupportedPaths.contains(helperURL.path) || cancelFlag.isCancelled {
            return nil
        }
        sweepOrphanBuffersIfNeededLocked()

        for attempt in 0..<2 {
            if cancelFlag.isCancelled { return nil }
            guard ensureRunningLocked(helperURL: helperURL) else {
                return nil
            }

            let width = image.width
            let height = image.height
            guard width > 0, height > 0 else { return [] }
            let bytesPerRow = width * 4
            let byteCount = bytesPerRow * height
            shmSequence += 1
            let bufferPath = FileManager.default.temporaryDirectory
                .appendingPathComponent("ShotLens-OCR-Buf-\(getpid())-\(shmSequence).raw")
                .path

            guard writeImageToSharedBuffer(image, bufferPath: bufferPath, width: width, height: height, bytesPerRow: bytesPerRow, byteCount: byteCount) else {
                return nil
            }
            shutdownLock.withLock { liveBufferPath = bufferPath }
            defer {
                shutdownLock.withLock {
                    if liveBufferPath == bufferPath { liveBufferPath = nil }
                }
                _ = bufferPath.withCString { Darwin.unlink($0) }
            }

            if cancelFlag.isCancelled { return nil }

            let requestID = nextRequestID
            nextRequestID += 1
            let request = DaemonRequest(
                id: requestID,
                kind: "ocr",
                shmPath: bufferPath,
                width: width,
                height: height,
                bytesPerRow: bytesPerRow,
                byteCount: byteCount,
                allowEdgeText: true,
                fast: fast
            )
            let timeoutMs: Int32 = fast ? 15_000 : 40_000
            if let response = sendAndReceiveLocked(request, timeoutMs: timeoutMs, cancelFlag: cancelFlag),
               response.id == requestID,
               response.ok,
               let blocks = response.blocks {
                didWarmup = true
                return blocks.map(\.textBlock)
            }

            // 取消或异常后重置子进程（防止错位响应滞留管道）；已取消时不再重试。
            tearDownLocked()
            if cancelFlag.isCancelled || attempt == 1 {
                return nil
            }
        }
        return nil
    }

    private func sweepOrphanBuffersIfNeededLocked() {
        guard !didSweepOrphanBuffers else { return }
        didSweepOrphanBuffers = true
        let fm = FileManager.default
        let dir = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        let cutoff = Date().addingTimeInterval(-60)
        for name in names where name.hasPrefix("ShotLens-OCR-Buf-") && name.hasSuffix(".raw") {
            let url = dir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: url.path),
               let mdate = attrs[.modificationDate] as? Date,
               mdate < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func writeImageToSharedBuffer(
        _ image: CGImage,
        bufferPath: String,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        byteCount: Int
    ) -> Bool {
        _ = bufferPath.withCString { Darwin.unlink($0) }
        let fd = bufferPath.withCString { Darwin.open($0, O_CREAT | O_EXCL | O_RDWR, mode_t(0o600)) }
        guard fd >= 0 else { return false }
        defer { close(fd) }

        guard ftruncate(fd, off_t(byteCount)) == 0 else {
            _ = bufferPath.withCString { Darwin.unlink($0) }
            return false
        }
        guard let mapped = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapped != MAP_FAILED else {
            _ = bufferPath.withCString { Darwin.unlink($0) }
            return false
        }
        defer { munmap(mapped, byteCount) }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: mapped,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            _ = bufferPath.withCString { Darwin.unlink($0) }
            return false
        }
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }

    private func ensureRunningLocked(helperURL: URL) -> Bool {
        if unsupportedPaths.contains(helperURL.path) {
            return false
        }
        if let process, process.isRunning, helperPath == helperURL.path {
            return true
        }
        tearDownLocked()

        signal(SIGPIPE, SIG_IGN)
        let proc = Process()
        proc.executableURL = helperURL
        proc.arguments = ["--server"]

        let inPipe = Pipe()
        let outPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return false
        }
        try? inPipe.fileHandleForReading.close()
        try? outPipe.fileHandleForWriting.close()

        self.process = proc
        self.helperPath = helperURL.path
        self.stdinHandle = inPipe.fileHandleForWriting
        self.stdoutHandle = outPipe.fileHandleForReading
        self.readBuffer.removeAll(keepingCapacity: true)
        self.didWarmup = false
        shutdownLock.withLock { liveProcess = proc }

        switch readLineLocked(timeoutMs: 4_000, cancelFlag: nil) {
        case .line(let readyLine):
            if let ready = try? JSONDecoder().decode(DaemonReady.self, from: readyLine), ready.ready {
                return true
            }
            // 输出非协议握手内容（例如测试替身不支持 --server）：标记为不支持并走单次子进程回退。
            tearDownLocked()
            unsupportedPaths.insert(helperURL.path)
            return false
        case .eof:
            tearDownLocked()
            unsupportedPaths.insert(helperURL.path)
            return false
        case .timeout, .cancelled:
            // 冷启偶发超时（如系统首次验签/高负载）不能永久拉黑，只清理本次子进程。
            tearDownLocked()
            return false
        }
    }

    private func sendAndReceiveLocked(
        _ request: DaemonRequest,
        timeoutMs: Int32,
        cancelFlag: DaemonCancelFlag?
    ) -> DaemonResponse? {
        guard let stdinHandle,
              var payload = try? JSONEncoder().encode(request) else {
            return nil
        }
        payload.append(0x0A)
        let writeFD = stdinHandle.fileDescriptor
        let wroteAll = payload.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(writeFD, base.advanced(by: total), raw.count - total)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    return false
                }
                total += n
            }
            return true
        }
        guard wroteAll else { return nil }
        guard case .line(let lineData) = readLineLocked(timeoutMs: timeoutMs, cancelFlag: cancelFlag) else {
            return nil
        }
        return try? JSONDecoder().decode(DaemonResponse.self, from: lineData)
    }

    private func readLineLocked(timeoutMs: Int32, cancelFlag: DaemonCancelFlag?) -> ReadLineOutcome {
        guard let stdoutHandle else { return .eof }
        let fd = stdoutHandle.fileDescriptor
        let deadline = ProcessInfo.processInfo.systemUptime + Double(timeoutMs) / 1_000.0
        var chunk = [UInt8](repeating: 0, count: 65_536)

        while true {
            if cancelFlag?.isCancelled == true {
                return .cancelled
            }
            if let newlineIdx = readBuffer.firstIndex(of: 0x0A) {
                let line = Data(readBuffer[..<newlineIdx])
                readBuffer.removeSubrange(...newlineIdx)
                return .line(line)
            }
            let remainingMs = Int32(max(0, (deadline - ProcessInfo.processInfo.systemUptime) * 1_000.0))
            if remainingMs <= 0 {
                return .timeout
            }
            let sliceMs = min(remainingMs, 100)
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, sliceMs)
            if rc < 0 {
                if errno == EINTR { continue }
                return .eof
            }
            if rc == 0 {
                continue
            }
            let bytesRead = chunk.withUnsafeMutableBytes { buf -> Int in
                guard let base = buf.baseAddress else { return -1 }
                return Darwin.read(fd, base, buf.count)
            }
            if bytesRead > 0 {
                readBuffer.append(contentsOf: chunk[..<bytesRead])
            } else if bytesRead == 0 {
                return .eof
            } else {
                if errno == EINTR { continue }
                return .eof
            }
        }
    }

    private func tearDownLocked() {
        try? stdinHandle?.close()
        try? stdoutHandle?.close()
        stdinHandle = nil
        stdoutHandle = nil
        readBuffer.removeAll(keepingCapacity: false)
        if let proc = process {
            shutdownLock.withLock {
                if liveProcess === proc { liveProcess = nil }
            }
            if proc.isRunning {
                proc.terminate()
            }
        }
        process = nil
        helperPath = nil
        didWarmup = false
    }
}

private final class DaemonCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private final class DaemonStateHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var state: DaemonResumeState?
    private var cancelled = false

    func install(state: DaemonResumeState) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        self.state = state
        return true
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = state
        state = nil
        lock.unlock()
        current?.resume(.failure(CancellationError()))
    }
}

private final class DaemonResumeState: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private let continuation: CheckedContinuation<[TextBlock]?, Error>

    init(continuation: CheckedContinuation<[TextBlock]?, Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<[TextBlock]?, Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        continuation.resume(with: result)
    }
}

private final class OCRProcessOutputCollector: @unchecked Sendable {
    let stdout = Pipe()
    let stderr = Pipe()

    private let group = DispatchGroup()
    private let lock = NSLock()
    private var outputData = Data()
    private var errorData = Data()

    func start() {
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            outputData = data
            lock.unlock()
            group.leave()
        }

        group.enter()
        DispatchQueue.global(qos: .utility).async { [self] in
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            lock.lock()
            errorData = data
            lock.unlock()
            group.leave()
        }
    }

    func closeWriters() {
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
    }

    func finish(_ completion: @escaping @Sendable (Data, Data) -> Void) {
        group.notify(queue: .global(qos: .userInitiated)) { [self] in
            lock.lock()
            let output = outputData
            let error = errorData
            lock.unlock()
            completion(output, error)
        }
    }
}

private final class OCRProcessController: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var resumeState: OCRProcessResumeState?
    private var wasCancelled = false

    func install(process: Process, resumeState: OCRProcessResumeState) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !wasCancelled else {
            resumeState.resume(.failure(CancellationError()))
            return false
        }
        self.process = process
        self.resumeState = resumeState
        return true
    }

    func complete(_ result: Result<[TextBlock], Error>) {
        lock.lock()
        guard let state = resumeState else {
            lock.unlock()
            return
        }
        resumeState = nil
        process = nil
        lock.unlock()
        state.resume(result)
    }

    func cancel() {
        lock.lock()
        wasCancelled = true
        let state = resumeState
        let runningProcess = process
        resumeState = nil
        process = nil
        lock.unlock()
        state?.resume(.failure(CancellationError()))
        if runningProcess?.isRunning == true {
            runningProcess?.terminate()
        }
    }

    func timeout() {
        lock.lock()
        let state = resumeState
        let runningProcess = process
        resumeState = nil
        process = nil
        lock.unlock()
        state?.resume(.failure(OCREngineError.helperTimedOut))
        if runningProcess?.isRunning == true {
            runningProcess?.terminate()
        }
    }

    func shouldTerminateStartedProcess() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return wasCancelled
    }
}

private final class OCRProcessResumeState: @unchecked Sendable {
    private let lock = NSLock()
    private var hasResumed = false
    private let continuation: CheckedContinuation<[TextBlock], Error>

    init(continuation: CheckedContinuation<[TextBlock], Error>) {
        self.continuation = continuation
    }

    func resume(_ result: Result<[TextBlock], Error>) {
        lock.lock()
        defer { lock.unlock() }
        guard !hasResumed else { return }
        hasResumed = true

        switch result {
        case .success(let blocks):
            continuation.resume(returning: blocks)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}

private struct OCRBlockDTO: Decodable {
    let text: String
    let boundingBox: OCRRectDTO
    let detectedLanguage: String
    let visualStyle: TextBlockVisualStyle?
    let englishRuns: [OCRRunDTO]?
    let selectableRuns: [OCRSelectableRunDTO]?

    var textBlock: TextBlock {
        TextBlock(
            text: text.normalizedOCRText,
            boundingBox: boundingBox.cgRect,
            detectedLanguage: detectedLanguage,
            visualStyle: visualStyle ?? .unknown,
            englishRuns: (englishRuns ?? []).map(\.textRun),
            selectableRuns: (selectableRuns ?? []).map(\.selectableRun)
        )
    }
}

private struct OCRSelectableRunDTO: Decodable {
    let location: Int
    let length: Int
    let boundingBox: OCRRectDTO

    var selectableRun: SelectableTextRun {
        SelectableTextRun(range: NSRange(location: location, length: length), boundingBox: boundingBox.cgRect)
    }
}

private struct OCRRunDTO: Decodable {
    let text: String
    let boundingBox: OCRRectDTO

    var textRun: TextRun {
        TextRun(text: text, boundingBox: boundingBox.cgRect)
    }
}

private struct OCRRectDTO: Decodable {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

enum OCREngineError: LocalizedError {
    case imageEncodingFailed
    case helperMissing
    case helperTimedOut
    case helperFailed(statusCode: Int32)
    case invalidHelperOutput

    var errorDescription: String? {
        switch self {
        case .imageEncodingFailed:
            return "OCR 临时图像写入失败"
        case .helperMissing:
            return "OCR helper 不存在或不可执行"
        case .helperTimedOut:
            return "OCR helper 执行超时"
        case .helperFailed(let statusCode):
            return "OCR helper 执行失败：\(statusCode)"
        case .invalidHelperOutput:
            return "OCR helper 输出无效"
        }
    }

    var failureKind: PipelineFailureKind {
        switch self {
        case .helperMissing:
            return .ocrHelperMissing
        case .helperTimedOut:
            return .ocrTimedOut
        case .imageEncodingFailed, .helperFailed, .invalidHelperOutput:
            return .ocrFailed
        }
    }
}

extension OCREngineError: ShotLensDiagnosticError {
    var diagnosticCode: String {
        switch self {
        case .imageEncodingFailed:
            return "ocr.image_encoding_failed"
        case .helperMissing:
            return "ocr.helper_missing"
        case .helperTimedOut:
            return "ocr.helper_timed_out"
        case .helperFailed:
            return "ocr.helper_failed"
        case .invalidHelperOutput:
            return "ocr.invalid_output"
        }
    }

    var diagnosticMetadata: [String: String] {
        if case .helperFailed(let statusCode) = self {
            return ["error_number": String(statusCode)]
        }
        return [:]
    }
}

private extension String {
    var normalizedOCRText: String {
        var value = replacingOccurrences(
            of: #"\bAl\b"#,
            with: "AI",
            options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"\b[Aa] im tokens\b"#,
            with: "a 1m tokens",
            options: .regularExpression
        )
        value = value.replacingOccurrences(
            of: #"\bim tokens\b"#,
            with: "1m tokens",
            options: .regularExpression
        )
        return value
    }
}
