import AppKit
import IOSurface
import OSLog

/// What shows the pages: `PagedCanvas` or `WebtoonCanvas`.
@MainActor protocol ReaderCanvas: AnyObject {
    /// A page was chosen, or a preference changed. `restarting`: shows the page from its start.
    func refresh(restarting: Bool)
    func imageArrived(_ page: Int)
    /// Scrolls down, or up if negative; false when already at the edge.
    func scroll(by distance: CGFloat) -> Bool
    var screenHeight: CGFloat { get }
    /// In the webtoon, the last page is on the screen, with its image.
    var isAtEnd: Bool { get }
    func toggleFullScreen()
    var isFullScreen: Bool { get }
}

/// An open book: page, preferences and images near the page. The behavior is that of linux/src/reader.rs.
@MainActor @Observable final class Reader {
    let book: Book
    /// The chapter of the server that the book is; nil for a file.
    let chapter: ChapterReading?
    private let serverKey: String
    private let path: String
    private let preferences: Preferences
    private let close: () -> Void
    @ObservationIgnored weak var canvas: (any ReaderCanvas)?

    private(set) var current: Int { didSet { if current != oldValue, chapter == nil { preferences.setPage(current, of: path) } } }
    /// Pages on the screen in the paged modes: 1 or 2.
    private(set) var shown = 1
    private(set) var images: [Int: IOSurface] = [:]
    private(set) var failures: [Int: String] = [:]
    /// Said once in the log of the system, without what is read: `check_release.py` waits for it.
    @ObservationIgnored private(set) var hasShownPage = false
    @ObservationIgnored private var tasks: [Int: Task<Void, Never>] = [:]

    var mode: ReadingMode {
        didSet {
            guard mode != oldValue else { return }
            saveStyle()
            if mode == .webtoon || oldValue == .webtoon {
                // The other canvas takes over, and asks for its pages.
                canvas = nil
            } else {
                // One page or two: the same canvas.
                refresh(restarting: true)
            }
        }
    }
    var direction: ReadingDirection {
        didSet {
            saveStyle()
            refresh(restarting: true)
        }
    }
    var fit: PageFit {
        didSet {
            preferences.fit = fit
            refresh(restarting: true)
        }
    }
    private(set) var webtoonWidth: Double

    /// The bar with the page slider.
    private(set) var barShown = true
    @ObservationIgnored var pointerOverBar = false
    @ObservationIgnored private var barTimer: Task<Void, Never>?
    let notices = Notices()
    var title: String { chapter.map { "\($0.manga.title) – \(book.title)" } ?? book.title }

    /// A file or folder, by its path, or a chapter of the server with this key.
    init(book: Book, path: String = "", chapter: ChapterReading? = nil, server: String = "", preferences: Preferences,
         close: @escaping () -> Void) {
        self.book = book
        self.chapter = chapter
        serverKey = server
        self.path = path
        self.preferences = preferences
        self.close = close
        if let chapter {
            current = chapter.firstPage
            (mode, direction) = preferences.style(of: chapter.manga, on: server)
        } else {
            current = min(preferences.page(of: path) ?? book.start, book.pageCount - 1)
            (mode, direction) = (preferences.mode, preferences.direction)
        }
        fit = preferences.fit
        webtoonWidth = preferences.webtoonWidth
        showBar()
    }

    /// Frees everything. The reader is not used afterwards.
    func end() {
        for task in tasks.values { task.cancel() }
        barTimer?.cancel()
        chapter?.end()
        tasks = [:]
        images = [:]
        book.close()
    }

    // MARK: Images

    var pagesOnScreen: ClosedRange<Int> { current...(mode == .webtoon ? current : min(current + shown, book.pageCount) - 1) }
    var isLoading: Bool { pagesOnScreen.contains { images[$0] == nil && failures[$0] == nil } }

    /// Loads these pages, the first ones first, and forgets the ones not in `kept`.
    func load(_ pages: [Int], keeping kept: ClosedRange<Int>) {
        for (page, task) in tasks where !kept.contains(page) {
            task.cancel()
            tasks[page] = nil
        }
        for page in images.keys where !kept.contains(page) { images[page] = nil }
        // Forgotten too, so that coming back to the page tries again.
        for page in failures.keys where !kept.contains(page) { failures[page] = nil }
        for page in pages where images[page] == nil && tasks[page] == nil && failures[page] == nil {
            tasks[page] = Task { [weak self, book] in
                let result: Result<IOSurface, any Error>
                do { result = .success(try await book.page(page)) } catch { result = .failure(error) }
                guard let self, !Task.isCancelled else { return }
                tasks[page] = nil
                switch result {
                case .success(let image): images[page] = image
                case .failure(let error): failures[page] = reason(error)
                }
                if mode != .webtoon, page == current || page == current + 1 { showPaged() }
                canvas?.imageArrived(page)
            }
        }
    }

    /// Said by the canvas, when the image of the current page is in a layer of a window.
    func pageWasShown() {
        if hasShownPage { return }
        hasShownPage = true
        Logger(subsystem: Bundle.main.bundleIdentifier ?? "Traco", category: "reader").notice("first page shown")
    }

    // MARK: Paged modes

    private var flow: PageFlow {
        PageFlow(count: book.pageCount, double: mode == .double) { [images] in
            images[$0].map { $0.width > $0.height ? .wide : .narrow } ?? .unknown
        }
    }

    /// Decides whether the page has a pair and loads the pages around.
    func showPaged() {
        shown = flow.pairsWithNext(current) ? 2 : 1
        report()
        let last = min(current + 5, book.pageCount - 1)
        // Pages already seen stay longer: going back fast in double page needs to know their proportions.
        load(Array(current...last) + (max(0, current - 2)..<current).reversed(), keeping: max(0, current - 4)...last)
    }

    // MARK: Navigation

    func next() {
        if mode == .webtoon {
            if canvas?.scroll(by: screenful) == false { goForward() }
        } else if let page = flow.next(after: current) {
            go(to: page)
        } else {
            goForward()
        }
    }

    func previous() {
        if mode == .webtoon {
            if canvas?.scroll(by: -screenful) == false { goBack() }
        } else if let page = flow.previous(before: current) {
            go(to: page)
        } else {
            goBack()
        }
    }

    private func goForward() { chapter == nil ? notices.show(String(localized: "End of file")) : nextChapter() }
    /// To the last page of the previous chapter, where the reading of it ended.
    private func goBack() { chapter == nil ? notices.show(String(localized: "This is the first page")) : previousChapter(.lastPage) }

    func nextChapter() {
        if chapter?.go(1, .resume) == false { notices.show(String(localized: "There is no next chapter")) }
    }

    func previousChapter(_ start: ReadingSession.Start = .resume) {
        if chapter?.go(-1, start) == false { notices.show(String(localized: "This is the first chapter")) }
    }

    /// Left side, by key, click or gesture: goes forward when reading from right to left.
    func left() { isRightToLeft ? next() : previous() }
    func right() { isRightToLeft ? previous() : next() }
    var isRightToLeft: Bool { mode != .webtoon && direction == .rightToLeft }

    func go(to page: Int) {
        let page = page.clamped(to: 0...book.pageCount - 1)
        guard page != current else { return }
        current = page
        refresh(restarting: true)
        announcePage()
    }

    /// The webtoon was scrolled to another page.
    func scrolled(to page: Int) {
        guard page != current else { return }
        current = page
        announcePage()
    }

    /// Tells the chapter what is on the screen. A page still loading, or that failed, does not finish it.
    func report() {
        guard let chapter else { return }
        let isAtEnd = mode == .webtoon ? canvas?.isAtEnd == true
            : pagesOnScreen.upperBound == book.pageCount - 1 && pagesOnScreen.allSatisfy { images[$0] != nil }
        chapter.shows(current, isEnd: isAtEnd)
    }

    private var screenful: CGFloat { (canvas?.screenHeight ?? 0) * 0.85 }

    /// Down or up the page, and to the next one after its edge. The webtoon only scrolls.
    private func move(by distance: CGFloat) {
        if canvas?.scroll(by: distance) != false || mode == .webtoon { return }
        distance > 0 ? next() : previous()
    }

    private func refresh(restarting: Bool) {
        if mode != .webtoon { showPaged() }
        canvas?.refresh(restarting: restarting)
    }

    // MARK: Preferences

    private func saveStyle() {
        if let chapter { return preferences.setStyle(mode, direction, of: chapter.manga, on: serverKey) }
        preferences.mode = mode
        preferences.direction = direction
    }

    /// The bar tells which one it is now.
    func cycleMode() {
        mode = ReadingMode.allCases.after(mode)
        showBar()
    }

    func cycleFit() {
        guard mode != .webtoon else { return }
        fit = PageFit.allCases.after(fit)
        showBar()
    }

    func zoom(to width: Double) {
        guard mode == .webtoon else { return }
        webtoonWidth = width.clamped(to: Preferences.webtoonWidths)
        preferences.webtoonWidth = webtoonWidth
        refresh(restarting: false)
        notices.show(String(localized: "Width: \(Int(webtoonWidth)) px"))
    }

    func zoomIn() { zoom(to: webtoonWidth + 80) }
    func zoomOut() { zoom(to: webtoonWidth - 80) }

    // MARK: Keyboard

    /// The keys of the Linux app, without ⌘: those are in the menus. False if the key is not one of them.
    func press(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.isDisjoint(with: [.command, .control, .option]) else { return false }
        let line: CGFloat = 120
        switch event.specialKey {
        case .leftArrow: left()
        case .rightArrow: right()
        case .downArrow: move(by: line)
        case .upArrow: move(by: -line)
        case .pageDown: mode == .webtoon ? next() : move(by: screenful)
        case .pageUp, .delete, .backspace: mode == .webtoon ? previous() : move(by: -screenful)
        case .home: go(to: 0)
        case .end: go(to: book.pageCount - 1)
        case .tab: toggleBar()
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "h", "a": left()
            case "l", "d": right()
            case "j", "s": move(by: line)
            case "k", "w": move(by: -line)
            case " ": mode == .webtoon ? next() : move(by: screenful)
            case "m": cycleMode()
            case "z": cycleFit()
            case "]", "n": if chapter == nil { return false } else { nextChapter() }
            case "[", "p": if chapter == nil { return false } else { previousChapter() }
            case "f": canvas?.toggleFullScreen()
            case "\u{1b}": canvas?.isFullScreen == true ? canvas?.toggleFullScreen() : close()
            default: return false
            }
        }
        return true
    }

    // MARK: Bar

    func showBar() {
        barShown = true
        barTimer?.cancel()
        barTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            // With VoiceOver, what hides by itself cannot be found.
            guard !Task.isCancelled, let self, !pointerOverBar, !NSWorkspace.shared.isVoiceOverEnabled else { return }
            hideBar()
        }
    }

    func toggleBar() { barShown ? hideBar() : showBar() }

    private func hideBar() {
        barTimer?.cancel()
        barShown = false
        if NSApp.isActive { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    var pageDescription: String {
        let pages = pagesOnScreen
        return pages.count == 2
            ? String(localized: "Pages \(pages.lowerBound + 1) and \(pages.upperBound + 1) of \(book.pageCount)")
            : String(localized: "Page \(current + 1) of \(book.pageCount)")
    }

    private func announcePage() { Notices.announce(pageDescription) }
}

private extension Array where Element: Equatable {
    func after(_ element: Element) -> Element { self[((firstIndex(of: element) ?? -1) + 1) % count] }
}
