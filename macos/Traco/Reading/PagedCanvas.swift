import AppKit

/// One or two pages at a time.
final class PagedCanvas: PageScrollView, ReaderCanvas {
    /// What a trackpad gesture does, decided as soon as its direction is clear. A gesture turns one page,
    /// or scrolls: one that reaches the edge of the page does not turn it by accident.
    private enum Gesture { case undecided(CGVector), scrolling, turned }

    private var layers: [CALayer] = []
    private var gesture = Gesture.turned
    private var lastTurn: TimeInterval = 0
    /// The page is shown from its start until scrolled, also when its size becomes known.
    private var atStart = true

    override init(_ reader: Reader) {
        super.init(reader)
        layers = [makePageLayer(), makePageLayer()]
        for layer in layers { pages.layer!.addSublayer(layer) }
        reader.canvas = self
        reader.showPaged()
        place()
    }

    func refresh(restarting: Bool) {
        if restarting { atStart = true }
        place()
    }

    func imageArrived(_ page: Int) { if reader.pagesOnScreen.contains(page) { place() } }

    override func place() {
        guard bounds.width > 1, bounds.height > 1, !layers.isEmpty else { return }
        let numbers = reader.isRightToLeft ? Array(reader.pagesOnScreen.reversed()) : Array(reader.pagesOnScreen)
        let images = numbers.map { reader.images[$0] }
        let layout = PageLayout.frames(images.map { $0.map { CGSize(width: $0.width, height: $0.height) } },
                                       fit: reader.fit, screen: bounds.size, scale: window?.backingScaleFactor ?? 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hasVerticalScroller = reader.fit != .page
        hasHorizontalScroller = reader.fit != .page
        pages.setFrameSize(layout.content)
        for (index, layer) in layers.enumerated() {
            layer.contents = index < images.count ? images[index] : nil
            if index < images.count { layer.frame = layout.pages[index] }
        }
        if atStart { moveTo(CGPoint(x: reader.isRightToLeft ? layout.content.width - bounds.width : 0, y: 0)) }
        CATransaction.commit()
        if window != nil, reader.images[reader.current] != nil { reader.pageWasShown() }
    }

    /// Only asked of the webtoon.
    var isAtEnd: Bool { false }

    override func scroll(by distance: CGFloat) -> Bool {
        let scrolled = super.scroll(by: distance)
        if scrolled { atStart = false }
        return scrolled
    }

    private func canScroll(sideways distance: CGFloat) -> Bool {
        let visible = contentView.bounds
        return distance > 0 ? visible.maxX < pages.frame.width - 1 : visible.minX > 1
    }

    override func scrollWheel(with event: NSEvent) {
        // The content follows the fingers: moving them left or up goes right or down.
        let step = CGVector(dx: -event.scrollingDeltaX, dy: -event.scrollingDeltaY)
        if event.phase.isEmpty, event.momentumPhase.isEmpty {
            wheel(step.dy, event)
            return
        }
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) { gesture = .undecided(.zero) }
        switch gesture {
        case .turned: return
        case .scrolling: follow(step)
        case .undecided(let sum):
            let sum = CGVector(dx: sum.dx + step.dx, dy: sum.dy + step.dy)
            gesture = .undecided(sum)
            guard max(abs(sum.dx), abs(sum.dy)) > 12 else { return }
            let sideways = abs(sum.dx) > abs(sum.dy)
            if sideways ? canScroll(sideways: sum.dx) : canScroll(by: sum.dy) {
                gesture = .scrolling
                atStart = false
                follow(sum)
            } else {
                gesture = .turned
                if sideways { sum.dx > 0 ? reader.right() : reader.left() } else { sum.dy > 0 ? reader.next() : reader.previous() }
            }
        }
    }

    /// Not left to NSScrollView, which ignores a gesture whose beginning it did not get.
    private func follow(_ step: CGVector) {
        moveTo(CGPoint(x: contentView.bounds.minX + step.dx, y: contentView.bounds.minY + step.dy))
    }

    /// A mouse wheel, which has no gestures: scrolls to the edge of the page, then turns, not too fast.
    private func wheel(_ distance: CGFloat, _ event: NSEvent) {
        if canScroll(by: distance) {
            atStart = false
            super.scrollWheel(with: event)
        } else if abs(distance) > 0.3, event.timestamp - lastTurn > 0.18 {
            lastTurn = event.timestamp
            distance > 0 ? reader.next() : reader.previous()
        }
    }
}
