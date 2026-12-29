import AppKit
import IOSurface

/// What the two canvases share: keyboard, clicks, full screen and accessibility.
class PageScrollView: NSScrollView {
    let reader: Reader
    let pages = FlippedView()

    init(_ reader: Reader) {
        self.reader = reader
        super.init(frame: .zero)
        automaticallyAdjustsContentInsets = false
        // Over the page: bars that take space would change the page size, and that the bars.
        scrollerStyle = .overlay
        autohidesScrollers = true
        backgroundColor = .underPageBackgroundColor
        pages.wantsLayer = true
        documentView = pages
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: String(localized: "Next page")) { [weak reader] in reader?.next(); return true },
            NSAccessibilityCustomAction(name: String(localized: "Previous page")) { [weak reader] in reader?.previous(); return true },
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func accessibilityLabel() -> String? { reader.pageDescription }
    override func accessibilityChildren() -> [Any]? { [] }

    // MARK: Layout

    /// Puts everything in place for the present size.
    func place() {}

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        place()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        place()
    }

    func moveTo(_ point: CGPoint) {
        contentView.scroll(to: contentView.constrainBoundsRect(CGRect(origin: point, size: contentView.bounds.size)).origin)
        reflectScrolledClipView(contentView)
    }

    func makePageLayer() -> CALayer {
        let layer = CALayer()
        layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull(), "hidden": NSNull(), "onOrderIn": NSNull(),
                         "onOrderOut": NSNull()]
        // Large pages on small windows: without it, the dots of printed manga become patterns.
        layer.minificationFilter = .trilinear
        return layer
    }

    // MARK: Input

    override var acceptsFirstResponder: Bool { true }
    /// NSScrollView would pass the keyboard on to its document, which does not take it.
    override func becomeFirstResponder() -> Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        if !reader.press(event) { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self) }

    override func mouseUp(with event: NSEvent) {
        let side = convert(event.locationInWindow, from: nil).x / max(1, bounds.width)
        if reader.mode != .webtoon, side < 0.3 {
            reader.left()
        } else if reader.mode != .webtoon, side > 0.7 {
            reader.right()
        } else if event.clickCount == 2 {
            toggleFullScreen()
        } else {
            reader.toggleBar()
        }
    }

    // MARK: ReaderCanvas

    var screenHeight: CGFloat { contentView.bounds.height }
    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }
    func toggleFullScreen() { window?.toggleFullScreen(nil) }

    func canScroll(by distance: CGFloat) -> Bool {
        let visible = contentView.bounds
        return distance > 0 ? visible.maxY < pages.frame.height - 1 : visible.minY > 1
    }

    func scroll(by distance: CGFloat) -> Bool {
        guard canScroll(by: distance) else { return false }
        moveTo(CGPoint(x: contentView.bounds.minX, y: contentView.bounds.minY + distance))
        return true
    }
}

final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
