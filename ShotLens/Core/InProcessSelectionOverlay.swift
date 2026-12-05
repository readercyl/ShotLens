import AppKit
import CoreGraphics

@MainActor
final class InProcessSelectionOverlay {
    private var windows: [InProcessSelectionWindow] = []
    private var keyMonitor: Any?
    private var continuation: CheckedContinuation<CGRect?, Never>?
    private var didFinish = false

    func select(
        frozenScreenshot: FrozenScreenshot?,
        onSelectionChanged: ((CGRect) -> Void)? = nil
    ) async -> CGRect? {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            show(frozenScreenshot: frozenScreenshot, onSelectionChanged: onSelectionChanged)
        }
    }

    private func show(
        frozenScreenshot: FrozenScreenshot?,
        onSelectionChanged: ((CGRect) -> Void)?
    ) {
        let screens = NSScreen.screens
        let targetScreen = frozenScreenshot.flatMap { snapshot in
            screens.first { $0.frame == snapshot.screenRect }
        } ?? screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        guard let screen = targetScreen else {
            finish(with: nil)
            return
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor in
                    self?.finish(with: nil)
                }
                return nil
            }
            return event
        }

        let window = InProcessSelectionWindow(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.animationBehavior = .none
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        window.onCancel = { [weak self] in
            self?.finish(with: nil)
        }

        let view = InProcessSelectionView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.screenOrigin = screen.frame.origin
        view.backgroundImage = frozenScreenshot?.image
        view.onSelectionChanged = onSelectionChanged
        view.onComplete = { [weak self] rect in
            self?.finish(with: rect)
        }
        window.contentView = view
        window.orderFrontRegardless()
        window.makeKey()
        windows.append(window)
    }

    private func finish(with rect: CGRect?) {
        guard !didFinish else { return }
        didFinish = true

        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }

        let windows = self.windows
        self.windows = []
        windows.forEach { $0.close() }

        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: rect)
    }
}

private final class InProcessSelectionWindow: NSPanel {
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 {
            onCancel?()
            return
        }
        super.keyDown(with: event)
    }
}

private final class InProcessSelectionView: NSView {
    var screenOrigin: CGPoint = .zero
    var backgroundImage: CGImage? {
        didSet {
            if let backgroundImage {
                backgroundImageView.image = NSImage(cgImage: backgroundImage, size: bounds.size)
            } else {
                backgroundImageView.image = nil
            }
        }
    }
    var onSelectionChanged: ((CGRect) -> Void)?
    var onComplete: ((CGRect?) -> Void)?

    private let backgroundImageView: NonInteractiveImageView
    private let overlayView: SelectionDimOverlayView
    private var startPoint: CGPoint = .zero
    private var selectionRect: CGRect? {
        didSet {
            overlayView.selectionRect = selectionRect
        }
    }
    private var isDragging = false

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override init(frame frameRect: NSRect) {
        backgroundImageView = NonInteractiveImageView(frame: CGRect(origin: .zero, size: frameRect.size))
        overlayView = SelectionDimOverlayView(frame: CGRect(origin: .zero, size: frameRect.size))
        super.init(frame: frameRect)
        wantsLayer = true
        backgroundImageView.wantsLayer = true
        backgroundImageView.imageScaling = .scaleAxesIndependently
        backgroundImageView.autoresizingMask = [.width, .height]
        addSubview(backgroundImageView)
        overlayView.autoresizingMask = [.width, .height]
        addSubview(overlayView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        backgroundImageView.frame = bounds
        overlayView.frame = bounds
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        return bounds.contains(localPoint) ? self : nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        startPoint = convert(event.locationInWindow, from: nil)
        selectionRect = nil
        isDragging = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let current = convert(event.locationInWindow, from: nil)
        let rect = CGRect(
            x: min(startPoint.x, current.x),
            y: min(startPoint.y, current.y),
            width: abs(current.x - startPoint.x),
            height: abs(current.y - startPoint.y)
        )
        selectionRect = rect
        if rect.width >= 16, rect.height >= 16 {
            let screenRect = CGRect(
                x: rect.origin.x + screenOrigin.x,
                y: screenOrigin.y + bounds.height - rect.maxY,
                width: rect.width,
                height: rect.height
            )
            onSelectionChanged?(screenRect)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false

        guard let rect = selectionRect,
              rect.width >= 8,
              rect.height >= 8 else {
            onComplete?(nil)
            return
        }

        let screenRect = CGRect(
            x: rect.origin.x + screenOrigin.x,
            y: screenOrigin.y + bounds.height - rect.maxY,
            width: rect.width,
            height: rect.height
        )
        onComplete?(screenRect)
    }
}

private final class NonInteractiveImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

private final class SelectionDimOverlayView: NSView {
    var selectionRect: CGRect? {
        didSet {
            if let old = oldValue, let current = selectionRect {
                setNeedsDisplay(old.union(current).insetBy(dx: -4, dy: -4))
            } else {
                needsDisplay = true
            }
        }
    }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.36).setFill()
        dirtyRect.fill()

        if let selectionRect {
            let intersection = selectionRect.intersection(dirtyRect)
            if !intersection.isNull {
                NSColor.white.withAlphaComponent(0.12).setFill()
                intersection.fill()
            }
            NSColor.white.setStroke()
            let border = NSBezierPath(rect: selectionRect)
            border.lineWidth = 1
            border.stroke()
        }
    }
}
