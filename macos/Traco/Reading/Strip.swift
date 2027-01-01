import CoreGraphics

/// Where the pages of the webtoon mode go: a column, whose heights are known as the images arrive.
struct Strip {
    /// A place in the strip that does not depend on heights or width: a part of a page.
    struct Position: Equatable {
        var page: Int
        var part: CGFloat
    }

    /// Height over width of each page: 2:3 pages until the image tells.
    private(set) var ratios: [CGFloat]
    private(set) var width: CGFloat = 1
    /// Top of each page, and the end of the strip.
    private(set) var tops: [CGFloat]

    /// `known`: the ratios of the pages whose images are already there, which will not arrive again.
    init(count: Int, known: [Int: CGFloat] = [:]) {
        ratios = (0..<count).map { known[$0] ?? 1.5 }
        tops = Array(repeating: 0, count: count + 1)
        place()
    }

    var height: CGFloat { tops[ratios.count] }

    mutating func setWidth(_ width: CGFloat) {
        self.width = max(1, width)
        place()
    }

    /// Whether the page changed height.
    mutating func setRatio(_ ratio: CGFloat, of page: Int) -> Bool {
        if ratios[page] == ratio { return false }
        ratios[page] = ratio
        place()
        return true
    }

    /// The page at this height; the first or the last one, beyond the ends.
    func page(at y: CGFloat) -> Int {
        var low = 0, high = ratios.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if tops[middle] <= y { low = middle } else { high = middle - 1 }
        }
        return low
    }

    func position(at y: CGFloat) -> Position {
        let page = page(at: y)
        return Position(page: page, part: (y - tops[page]) / max(1, tops[page + 1] - tops[page]))
    }

    func y(of position: Position) -> CGFloat {
        tops[position.page] + position.part * (tops[position.page + 1] - tops[position.page])
    }

    /// The page being read with the screen at `y`: the last one that starts in its first third. At the
    /// end of the strip, the last page.
    func current(at y: CGFloat, screen: CGFloat) -> Int {
        y + screen >= height - 2 ? ratios.count - 1 : page(at: y + screen * 0.3)
    }

    func pages(from top: CGFloat, to bottom: CGFloat) -> ClosedRange<Int> {
        page(at: top)...page(at: max(top, bottom))
    }

    private mutating func place() {
        for page in ratios.indices { tops[page + 1] = tops[page] + ratios[page] * width }
    }
}
