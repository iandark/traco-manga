import Testing
@testable import Traco

/// The same cases as in linux/src/book.rs and linux/src/reader.rs.
struct PageRulesTests {
    @Test func naturalOrder() {
        let names = ["p10.jpg", "p2.jpg", "P1.jpg", "p02b.jpg", "cap 3/01.png", "cap 10/01.png"]
        #expect(names.sorted(by: PageNames.inOrder)
            == ["cap 3/01.png", "cap 10/01.png", "P1.jpg", "p2.jpg", "p02b.jpg", "p10.jpg"])
        #expect(PageNames.compare("page 007.jpg", "PAGE 7.JPG") == .orderedSame)
        #expect(PageNames.inOrder("99999999999999999999.jpg", "100000000000000000000.jpg"))
    }

    @Test func hiddenEntries() {
        #expect(PageNames.isHidden("__MACOSX/p1.jpg"))
        #expect(PageNames.isHidden("cap/._p1.jpg"))
        #expect(!PageNames.isHidden("cap/p1.jpg"))
        #expect(!PageNames.isHidden("./cap/p1.jpg"))
        #expect(PageNames.isPage("cap/P1.JPEG"))
        #expect(!PageNames.isPage("cap/ComicInfo.xml"))
    }

    @Test func doublePagePairs() {
        let flow = PageFlow(count: 6, double: true) { $0 == 3 ? .wide : .narrow }
        // Cover alone, 1+2 together, 2 cannot pair with wide 3, 3 is wide, 4+5, 5 is last.
        #expect((0..<6).map(flow.pairsWithNext) == [false, true, false, false, true, false])
    }

    /// Whatever is known of each page (3 states, 1 to 7 pages), none is skipped in either direction.
    @Test(arguments: [false, true]) func everyPageIsShown(double: Bool) {
        let shapes = PageShape.allCases
        for count in 1...7 {
            let powers = (0...count).map { n in (0..<n).reduce(1) { total, _ in total * 3 } }
            for combination in 0..<powers[count] {
                let flow = PageFlow(count: count, double: double) { shapes[combination / powers[$0] % 3] }
                func seen(from first: Int, _ move: (Int) -> Int?) -> Set<Int> {
                    var seen = Set<Int>(), page: Int? = first
                    while let current = page {
                        seen.insert(current)
                        if flow.pairsWithNext(current) { seen.insert(current + 1) }
                        page = move(current)
                    }
                    return seen
                }
                #expect(seen(from: 0, flow.next).count == count, "forward, \(count) pages, \(combination)")
                #expect(seen(from: count - 1, flow.previous).count == count, "back, \(count) pages, \(combination)")
            }
        }
    }
}
