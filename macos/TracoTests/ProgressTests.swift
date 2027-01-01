import Foundation
import Testing
@testable import Traco

/// The cases of linux/src/progress.rs and of the server chapters of linux/src/reader.rs, against a server that
/// answers as the pinned one.
@MainActor struct ProgressTests {
    private typealias Position = ReadingPosition
    private let server: FakeServer
    private let queue: ProgressQueue

    init() async throws {
        server = try await FakeServer()
        queue = ProgressQueue(api: server.api)
    }

    private func outcome(_ manga: Int? = nil) async -> ProgressQueue.Outcome { await queue.outcome(ofManga: manga, within: .seconds(10)) }

    private func save(_ chapter: Int, _ page: Int, _ isRead: Bool = false, manga: Int = 1) {
        queue.save(manga: manga, chapter: chapter, Position(page: page, isRead: isRead))
    }

    @Test func onlyTheNewestPositionIsSent() async {
        for page in 1...5 { save(10, page) }
        save(11, 1)
        #expect(await outcome() == .saved)
        #expect(server.log == ["progress 10:5", "progress 11:1"])
    }

    @Test func aManualMarkStaysAfterEarlierProgress() async throws {
        save(10, 3)
        try await queue.setRead([10], true)
        save(10, 6)
        #expect(await outcome() == .saved)
        #expect(server.log == ["progress 10:3", "read [10] true", "progress 10:6"])
    }

    /// Closing the reader asks about its manga, then quitting asks about everything: the first answer
    /// does not clear the failure for the second.
    @Test func aFailureIsReportedUntilItIsSaved() async {
        server.failing = [10]
        save(10, 30)
        #expect(await outcome(1) == .failed)
        #expect(await outcome() == .failed)
        #expect(await outcome(2) == .saved)
        #expect(server.log == ["progress 10:30 refused", "progress 10:30 refused"])
        server.failing = []
        #expect(queue.resend(10) == Position(page: 30, isRead: false))
        #expect(await outcome() == .saved)
        #expect(queue.resend(10) == nil)
    }

    @Test func aManualMarkReplacesOnlyOlderPositions() async throws {
        server.failing = [10, 11]
        save(10, 30)
        _ = await outcome()
        server.failing = [11]
        async let mark: Void = queue.setRead([10], true)
        await Task.yield()
        save(11, 4)
        try await mark
        #expect(queue.resend(10) == nil)
        #expect(await outcome(1) == .failed)
    }

    /// Page 1 fails after page 2 was queued: it must not pass for saved, nor for lost.
    @Test func aPositionStillQueuedIsNotTakenAsSaved() async {
        server.failing = [10]
        server.hold("updateChapter(", chapter: 10)
        save(10, 1)
        await server.waitForHeld()
        let first = queue.flush(ofManga: 1)
        save(10, 2)
        server.letGo()
        #expect(await first.value == .pending)
        #expect(await outcome(1) == .failed)
    }

    @Test func waitingHasALimit() async {
        server.hold("updateChapter(", chapter: 10)
        save(10, 1)
        await server.waitForHeld()
        #expect(await queue.outcome(within: .milliseconds(20)) == .timedOut)
        server.letGo()
        #expect(await outcome() == .saved)
    }

    // MARK: Reading

    /// What a reader sends that opens a chapter and then shows these pages.
    private func sent(_ start: ReadingSession.Start, _ at: (Int, Bool), _ count: Int, _ shown: [(Int, Bool)] = []) -> (Int, [Position]) {
        let opened = Position(page: at.0, isRead: at.1)
        var session = ReadingSession(start, at: opened, count: count, marks: 0)
        let all = [Position(page: session.firstPage, isRead: at.1)] + shown.map { Position(page: $0.0, isRead: $0.1) }
        return (session.firstPage, all.compactMap { session.shows($0) })
    }

    @Test func whatASessionSends() {
        // Opening sends nothing: not started, half read, and read, which opens to be read again.
        #expect(sent(.resume, (0, false), 20) == (0, []))
        #expect(sent(.resume, (12, false), 20) == (12, []))
        #expect(sent(.resume, (30, true), 40) == (0, []))
        // Past the pages that the server now gives.
        #expect(sent(.resume, (50, false), 20) == (19, []))
        #expect(sent(.resume, (50, false), 20, [(19, true)]) == (19, [Position(page: 19, isRead: true)]))
        // Finished without moving, once.
        #expect(sent(.resume, (0, false), 1, [(0, true), (0, true)]) == (0, [Position(page: 0, isRead: true)]))
        // Going back from the next chapter: its last page is not saved; moving from there is.
        #expect(sent(.lastPage, (5, false), 20, [(19, true)]) == (19, []))
        #expect(sent(.lastPage, (5, false), 20, [(19, true), (18, true)]) == (19, [Position(page: 18, isRead: true)]))
        // Back by hand, also to the page it opened at.
        #expect(sent(.resume, (10, false), 20, [(11, false), (10, false)]).1 == [Position(page: 11, isRead: false), Position(page: 10, isRead: false)])
    }

    private func chapter(_ id: Int) throws -> Chapter {
        try JSONDecoder().decode(Chapter.self, from: Data(#"""
            {"id":\#(id),"name":"c","sourceOrder":1,"uploadDate":"0","scanlator":null,"isRead":false,"isBookmarked":false,"isDownloaded":false,"lastPageRead":0}
            """#.utf8))
    }

    /// Opens a chapter as the reader does, and shows these pages.
    private func show(_ opened: OpenedChapter, _ chapter: Int, _ shown: [(Int, Bool)]) {
        var session = ReadingSession(.resume, at: opened.position, count: opened.pages.count, marks: opened.marks)
        for (page, isRead) in [(session.firstPage, opened.position.isRead)] + shown {
            if let position = session.shows(Position(page: page, isRead: isRead)) {
                queue.save(manga: 1, chapter: chapter, position, marks: session.dependsOnMarks)
            }
        }
    }

    /// Page 39 of a chapter read could not be saved; opening it again, at the first page, sends page 39.
    @Test func aPositionNotSavedIsSentAgainOnOpening() async throws {
        server.failing = [10]
        save(10, 39, true)
        _ = await outcome()
        server.failing = []
        show(try await queue.open(try chapter(10)), 10, [(0, true)])
        #expect(await outcome() == .saved)
        #expect(server.position(10) == Position(page: 39, isRead: true))
    }

    /// The last page could not be saved, and a mark by hand is being sent when the chapter opens
    /// there. Finishing without moving does not undo the mark, whichever comes first; turning a page does.
    @Test(arguments: [true, false]) func finishingAnOutdatedOpeningDoesNotUndoAMark(isConfirmedFirst: Bool) async throws {
        server.pageCounts[10] = 20
        server.failing = [10]
        save(10, 19)
        _ = await outcome()
        server.failing = []
        // As `open` does when its wait times out.
        let opened = OpenedChapter(pages: Array(repeating: "", count: 20), position: Position(page: 19, isRead: false), marks: queue.marks(of: 10))
        server.hold("updateChapters(", chapter: 10)
        let mark = Task { try await queue.setRead([10], true) }
        await server.waitForHeld()
        if !isConfirmedFirst { show(opened, 10, [(19, true)]) }
        server.letGo()
        try await mark.value
        if isConfirmedFirst { show(opened, 10, [(19, true)]) }
        #expect(await outcome() == .saved)
        #expect(server.position(10) == Position(page: 0, isRead: true))
        show(opened, 10, [(18, true)])
        #expect(await outcome() == .saved)
        #expect(server.position(10) == Position(page: 18, isRead: true))
    }

    /// The mark is confirmed while the answer with the chapter as it was is on its way.
    @Test func aMarkSavedWhileTheChapterIsFetchedStays() async throws {
        server.pageCounts[10] = 20
        server.chapters[10] = Position(page: 19, isRead: false)
        server.hold("fetchChapterPages", chapter: 10)
        let chapter = try chapter(10)
        let opening = Task { try await queue.open(chapter) }
        await server.waitForHeld()
        try await queue.setRead([10], true)
        server.letGo()
        let opened = try await opening.value
        #expect(opened.position == Position(page: 19, isRead: false))
        show(opened, 10, [(19, true)])
        #expect(await outcome() == .saved)
        #expect(server.position(10) == Position(page: 0, isRead: true))
    }

    /// A mark that the server refused does not keep the chapter from being finished.
    @Test func aMarkRefusedChangesNothing() async throws {
        server.pageCounts[10] = 1
        let opened = try await queue.open(try chapter(10))
        server.failing = [10]
        await #expect(throws: (any Error).self) { try await queue.setRead([10], true) }
        server.failing = []
        show(opened, 10, [(0, true)])
        #expect(await outcome() == .saved)
        #expect(server.position(10) == Position(page: 0, isRead: true))
    }

    // MARK: Trackers

    @Test func aFailureInOneMangaDoesNotStopTrackingAnother() async {
        server.failing = [10]
        save(10, 30)
        queue.track(2)
        queue.track(1)
        await queue.finish(within: .seconds(10))
        #expect(server.log == ["progress 10:30 refused", "progress 10:30 refused", "track 2"])
    }

    /// They get the progress after the server has it, never an older page than the server's.
    @Test func trackersAreAskedAfterTheNewestPosition() async {
        save(10, 3)
        queue.track(1)
        save(10, 5)
        _ = await outcome()
        #expect(await outcome() == .saved)
        await queue.finish(within: .seconds(10))
        #expect(server.log == ["progress 10:5", "track 1"])
    }

    /// Page 1 fails with page 2 queued behind the trackers, which wait for it: refused too, they are not asked.
    @Test func trackersWaitForAPositionStillQueued() async {
        server.failing = [10]
        server.hold("updateChapter(", chapter: 10)
        save(10, 1)
        await server.waitForHeld()
        let first = queue.flush(ofManga: 1)
        queue.track(1)
        save(10, 2)
        server.letGo()
        #expect(await first.value == .pending, "page 1 failed and page 2 was not sent yet")
        #expect(await outcome(1) == .failed)
        // The trackers may have been queued again after what the line above waited for.
        #expect(await outcome(1) == .failed)
        #expect(server.log == ["progress 10:1 refused", "progress 10:1 refused", "progress 10:2 refused", "progress 10:2 refused"])
        server.failing = []
        save(10, 3)
        queue.track(1)
        await queue.finish(within: .seconds(10))
        #expect(server.log.dropFirst(4) == ["progress 10:3", "track 1"])
    }

    @Test func trackersPutOffAreAskedOnceTheNextPositionIsSaved() async throws {
        server.failing = [10]
        server.hold("updateChapter(", chapter: 10)
        save(10, 1)
        await server.waitForHeld()
        queue.track(1)
        save(10, 2)
        server.letGo()
        // The first one is tried twice: accepted from the next one on.
        try await wait { server.log.count >= 2 }
        server.failing = []
        _ = await outcome()
        #expect(await outcome() == .saved)
        await queue.finish(within: .seconds(10))
        #expect(server.log.suffix(2) == ["progress 10:2", "track 1"])
    }

    /// The trackers are services of others. What is read meanwhile does not wait for them.
    @Test func aSlowTrackerDoesNotHoldThePositions() async {
        server.hold("trackProgress", chapter: 1)
        save(10, 3)
        queue.track(1)
        await server.waitForHeld()
        save(11, 1, manga: 2)
        queue.track(2)
        #expect(await outcome() == .saved)
        #expect(server.log == ["progress 10:3", "progress 11:1"])
        // Nor does the end of the app, for longer than its limit.
        let start = ContinuousClock.now
        await queue.finish(within: .milliseconds(200))
        #expect(ContinuousClock.now - start < .seconds(5))
        server.letGo()
        await queue.finish(within: .seconds(10))
        #expect(server.log.suffix(2) == ["track 1", "track 2"], "still one at a time")
    }
}
