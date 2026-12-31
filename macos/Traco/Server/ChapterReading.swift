import Foundation

/// What was sent of a chapter that is open: opening it writes nothing, what the reader does is saved.
/// The rules, and their reasons, are those of `Session` in linux/src/reader.rs.
struct ReadingSession {
    enum Start {
        /// Where the reading stopped, or the first page of a chapter already read.
        case resume
        /// Going back from the next chapter.
        case lastPage
    }

    /// The page shown first.
    let firstPage: Int
    private let opened: ReadingPosition
    private let isFromEnd: Bool
    private let marks: Int
    private var hasMoved = false
    /// The position the server has, or was sent last.
    private var sent: ReadingPosition

    /// `position` is the one the server has, or was just sent, and `marks` the manual marks then.
    init(_ start: Start, at position: ReadingPosition, count: Int, marks: Int) {
        firstPage = switch start {
        case .resume: position.isRead ? 0 : position.page.clamped(to: 0...count - 1)
        case .lastPage: count - 1
        }
        isFromEnd = start == .lastPage
        opened = position
        sent = position
        self.marks = marks
    }

    /// The marks that a position sent now depends on: a chapter finished without moving is decided by
    /// the position it opened at, which a mark saved since replaces.
    var dependsOnMarks: Int? { hasMoved ? nil : marks }

    /// The page is on the screen: returns the position to send, if any. Never one that the server has.
    mutating func shows(_ position: ReadingPosition) -> ReadingPosition? {
        if position.page != firstPage { hasMoved = true }
        let isFinished = position.isRead && !opened.isRead && !isFromEnd
        guard position != sent, hasMoved || isFinished else { return nil }
        sent = position
        return position
    }
}

/// A chapter ready to be read.
struct OpenedChapter: Sendable {
    let pages: [String]
    let position: ReadingPosition
    let marks: Int
}

extension ProgressQueue {
    /// The pages of a chapter and where it opens: the position that the server does not have, sent
    /// again, or the one of the server, or the one of the list. The marks are counted first, as one
    /// saved while the server answers makes that answer out of date.
    func open(_ chapter: Chapter) async throws -> OpenedChapter {
        // The list may be older than what was just read.
        _ = await outcome(within: .seconds(10))
        let marks = marks(of: chapter.id)
        let (pages, position) = try await api.pages(chapter.id)
        return OpenedChapter(pages: pages, position: resend(chapter.id) ?? position ?? chapter.position, marks: marks)
    }
}

/// The chapter of the server that a reader has open.
@MainActor final class ChapterReading {
    let manga: Manga
    private(set) var chapters: [Chapter]
    let index: Int
    /// Opens another chapter, by its place in the list.
    private let open: ([Chapter], Int, ReadingSession.Start) -> Void
    private let progress: ProgressQueue
    private var session: ReadingSession
    private var position: ReadingPosition
    private var timer: Task<Void, Never>?

    init(manga: Manga, chapters: [Chapter], index: Int, opened: OpenedChapter, start: ReadingSession.Start, progress: ProgressQueue,
         open: @escaping ([Chapter], Int, ReadingSession.Start) -> Void) {
        self.manga = manga
        self.chapters = chapters
        self.index = index
        self.open = open
        self.progress = progress
        session = ReadingSession(start, at: opened.position, count: opened.pages.count, marks: opened.marks)
        position = ReadingPosition(page: session.firstPage, isRead: opened.position.isRead)
        self.chapters[index].position = opened.position
    }

    var firstPage: Int { session.firstPage }
    func has(_ step: Int) -> Bool { chapters.indices.contains(index + step) }

    /// Another chapter, if there is one.
    func go(_ step: Int, _ start: ReadingSession.Start) -> Bool {
        guard has(step) else { return false }
        end()
        open(chapters, index + step, start)
        return true
    }

    /// Saved after a while, as pages may be turned fast. `isEnd`: the last page is on the screen, with its image.
    func shows(_ page: Int, isEnd: Bool) {
        let now = ReadingPosition(page: page, isRead: position.isRead || isEnd)
        guard now != position else { return }
        position = now
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(800))
            if !Task.isCancelled { self?.end() }
        }
    }

    /// Saves now what waits to be saved.
    func end() {
        timer?.cancel()
        timer = nil
        guard let position = session.shows(position) else { return }
        chapters[index].position = position
        progress.save(manga: manga.id, chapter: chapters[index].id, position, marks: session.dependsOnMarks)
    }
}
