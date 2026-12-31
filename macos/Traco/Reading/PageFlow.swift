/// What is known of a page's proportions: only its image, once it arrived, tells.
enum PageShape: CaseIterable {
    /// Still loading, or failed: it may turn out wide.
    case unknown
    case narrow
    case wide
}

/// Which pages share the screen in the paged modes: the rules of linux/src/reader.rs.
struct PageFlow {
    let count: Int
    let double: Bool
    let shape: (Int) -> PageShape

    /// Whether `page` shares the screen with the next one. The cover, the last page without a partner
    /// and wide pages (already a spread) stand alone, and so does a page next to one whose proportions
    /// are not known yet: if that one turned out wide, the pair would have hidden it.
    func pairsWithNext(_ page: Int) -> Bool {
        double && page > 0 && page + 1 < count && shape(page) == .narrow && shape(page + 1) == .narrow
    }

    /// The page after the screen showing `page`; nil past the last one.
    func next(after page: Int) -> Int? {
        let next = page + (pairsWithNext(page) ? 2 : 1)
        return next < count ? next : nil
    }

    /// Where the screen before `page` starts: two pages back only if they form a pair, so that none
    /// is skipped. Nil before the first page.
    func previous(before page: Int) -> Int? {
        let previous = page - (page >= 2 && pairsWithNext(page - 2) ? 2 : 1)
        return previous >= 0 ? previous : nil
    }
}
