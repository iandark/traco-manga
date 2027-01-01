import AppKit
import IOSurface

/// All pages in a column. Only the ones near the screen have a layer and an image.
final class WebtoonCanvas: PageScrollView, ReaderCanvas {
    private var strip: Strip
    private var layers: [Int: CALayer] = [:]
    /// What stays at the top of the screen when heights or the width change: the page asked for, until
    /// the reader scrolls. The end of the strip may not let it get there before the images arrive.
    private var position: Strip.Position
    /// The scroll is being moved from here, to keep the position. Not the reader's doing.
    private var placing = false
    private var screen = CGSize.zero

    override init(_ reader: Reader) {
        strip = Strip(count: reader.book.pageCount, known: reader.images.mapValues(Self.ratio))
        position = .init(page: reader.current, part: 0)
        super.init(reader)
        hasVerticalScroller = true
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification,
                                               object: contentView)
        reader.canvas = self
        place()
    }

    func refresh(restarting: Bool) {
        if restarting { position = .init(page: reader.current, part: 0) }
        place()
    }

    func imageArrived(_ page: Int) {
        guard let image = reader.images[page] else { return }
        layers[page]?.contents = image
        if strip.setRatio(Self.ratio(image), of: page) { place() } else { reader.report() }
        if window != nil, layers[reader.current]?.contents != nil { reader.pageWasShown() }
    }

    private static func ratio(_ image: IOSurface) -> CGFloat { CGFloat(image.height) / CGFloat(max(1, image.width)) }

    override func place() {
        guard bounds.width > 1, bounds.height > 1, pages.layer != nil else { return }
        screen = contentView.bounds.size
        strip.setWidth(min(bounds.width, reader.webtoonWidth))
        placing = true
        pages.setFrameSize(CGSize(width: bounds.width, height: max(bounds.height, strip.height)))
        moveTo(CGPoint(x: 0, y: strip.y(of: position)))
        placing = false
        update()
    }

    @objc private func boundsChanged() {
        // With another size, it is the window being resized: `place` comes next.
        guard !placing, contentView.bounds.size == screen else { return }
        position = strip.position(at: contentView.bounds.minY)
        reader.scrolled(to: strip.current(at: contentView.bounds.minY, screen: screen.height))
        update()
    }

    /// Loads from half a screen above to one and a half screens past the bottom, and keeps a little more than that.
    private func update() {
        let y = contentView.bounds.minY, height = screen.height
        let near = strip.pages(from: y - height * 0.5, to: y + height * 2.5)
        let kept = strip.pages(from: y - height * 2, to: y + height * 4)
        let first = strip.page(at: y)
        reader.load(near.filter { $0 >= first } + near.filter { $0 < first }.reversed(), keeping: kept)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (page, layer) in layers where !kept.contains(page) {
            layer.removeFromSuperlayer()
            layers[page] = nil
        }
        for page in kept {
            let layer = layers[page] ?? makePageLayer()
            if layers.updateValue(layer, forKey: page) == nil {
                layer.backgroundColor = NSColor.gray.withAlphaComponent(0.2).cgColor
                layer.contents = reader.images[page]
                pages.layer!.addSublayer(layer)
            }
            layer.frame = CGRect(x: (bounds.width - strip.width) / 2, y: strip.tops[page], width: strip.width,
                                 height: strip.tops[page + 1] - strip.tops[page])
        }
        CATransaction.commit()
        reader.report()
    }

    /// Not while a page on the screen is loading: with its real height, the end may be further down.
    var isAtEnd: Bool {
        let top = contentView.bounds.minY, bottom = top + screen.height, last = reader.book.pageCount - 1
        return (bottom >= strip.height - 2 || reader.current == last && strip.tops[last] < bottom)
            && strip.pages(from: top, to: bottom).allSatisfy { reader.images[$0] != nil }
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.modifierFlags.contains(.command) else { return super.scrollWheel(with: event) }
        if event.scrollingDeltaY != 0 { reader.zoom(to: reader.webtoonWidth + (event.scrollingDeltaY > 0 ? 1 : -1) * zoomStep(event)) }
    }

    /// A trackpad sends many small events for what is one step of a wheel.
    private func zoomStep(_ event: NSEvent) -> Double {
        event.hasPreciseScrollingDeltas ? abs(event.scrollingDeltaY) * 2 : 80
    }

    override func magnify(with event: NSEvent) { reader.zoom(to: reader.webtoonWidth * (1 + event.magnification)) }
}
