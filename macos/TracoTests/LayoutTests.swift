import CoreGraphics
import Testing
@testable import Traco

struct LayoutTests {
    private let screen = CGSize(width: 1000, height: 800)
    private let page = CGSize(width: 1000, height: 2000)

    @Test func fitPage() {
        let one = PageLayout.frames([page], fit: .page, screen: screen, scale: 2)
        #expect(one.content == screen && one.pages == [CGRect(x: 300, y: 0, width: 400, height: 800)])
        // Two touch at the center.
        let two = PageLayout.frames([page, page], fit: .page, screen: screen, scale: 2).pages
        #expect(two == [CGRect(x: 100, y: 0, width: 400, height: 800), CGRect(x: 500, y: 0, width: 400, height: 800)])
        let wide = PageLayout.frames([CGSize(width: 2000, height: 1000)], fit: .page, screen: screen, scale: 2).pages
        #expect(wide == [CGRect(x: 0, y: 150, width: 1000, height: 500)])
    }

    @Test func otherFits() {
        let width = PageLayout.frames([page], fit: .width, screen: screen, scale: 2)
        #expect(width.content == CGSize(width: 1000, height: 2000) && width.pages[0].size == width.content)
        #expect(PageLayout.frames([page, page], fit: .width, screen: screen, scale: 2).content == CGSize(width: 1000, height: 1000))
        #expect(PageLayout.frames([page], fit: .height, screen: screen, scale: 2).pages[0].size == CGSize(width: 400, height: 800))
        // A pixel of the image is a pixel of the screen; smaller than the screen, it is centered.
        #expect(PageLayout.frames([page], fit: .original, screen: screen, scale: 2).pages == [CGRect(x: 250, y: 0, width: 500, height: 1000)])
        #expect(PageLayout.frames([nil], fit: .original, screen: screen, scale: 2).pages[0].height == 800)
    }

    @Test func stripKeepsThePlace() {
        var strip = Strip(count: 4)
        strip.setWidth(100)
        #expect(strip.height == 600)
        let place = strip.position(at: 375)
        #expect(place == .init(page: 2, part: 0.5))
        // Other heights above, and another width: the same part of the same page.
        let changed = strip.setRatio(5, of: 0), again = strip.setRatio(5, of: 0)
        #expect(changed && !again)
        #expect(strip.y(of: place) == 725)
        strip.setWidth(200)
        #expect(strip.y(of: place) == 1450)
    }

    /// Their images do not arrive again.
    @Test func theStripStartsWithWhatIsKnown() {
        var strip = Strip(count: 3, known: [1: 0.5])
        strip.setWidth(100)
        #expect(strip.tops == [0, 150, 200, 350])
    }

    @Test func currentPageOfTheStrip() {
        var strip = Strip(count: 4)
        strip.setWidth(100)
        #expect(strip.current(at: 0, screen: 200) == 0)
        #expect(strip.current(at: 89, screen: 200) == 0)
        #expect(strip.current(at: 90, screen: 200) == 1)
        #expect(strip.current(at: 400, screen: 200) == 3)   // The end.
        #expect(strip.pages(from: -50, to: 151) == 0...1)
        #expect(strip.pages(from: 900, to: 1000) == 3...3)
    }
}
