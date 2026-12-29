import XCTest

/// Chapters of the server, and the progress kept there.
@MainActor final class ReaderE2E: E2ECase {
    func testProgressIsSavedResumedAndGoesOn() async throws {
        try await setPosition("Alpha", "Chapter 2", page: 12, isRead: false)
        try await setPosition("Alpha", "Chapter 3", page: 2, isRead: false)
        try launch()
        try openManga("Alpha")
        // A chapter of one page is finished by opening it.
        chapter("Chapter 1").click()
        try page(1, of: 1)
        try closeReader()
        try await eventually("chapter of one page finished") { try await position("Alpha", "Chapter 1").isRead }

        chapter("Chapter 2").click()
        try page(13, of: 20)
        key(.space)
        try page(14, of: 20)
        key(.space)
        try page(15, of: 20)
        try closeReader()
        try await eventually("page 15") { try await position("Alpha", "Chapter 2") == Position(page: 14, isRead: false) }

        chapter("Chapter 2").click()
        try page(15, of: 20)
        key(.end)
        try page(20, of: 20)
        try await eventually("finished") { try await position("Alpha", "Chapter 2") == Position(page: 19, isRead: true) }
        key("]", [])
        try page(3, of: 5)
        try closeReader()
        let next = try await position("Alpha", "Chapter 3")
        XCTAssertEqual(next, Position(page: 2, isRead: false), "opening keeps the position")
        // One already read starts again, and stays read.
        chapter("Chapter 2").click()
        try page(1, of: 20)
        try closeReader()
        let reread = try await position("Alpha", "Chapter 2")
        XCTAssertEqual(reread, Position(page: 19, isRead: true))
    }

    func testModesFitAndFullScreen() async throws {
        try await setPosition("Alpha", "Chapter 3", page: 2, isRead: false)
        try launch()
        try openManga("Alpha")
        chapter("Chapter 3").click()
        try page(3, of: 5)
        choose("Double page", in: "View")
        try see(app.windows.images.matching(NSPredicate(format: "label BEGINSWITH 'Pages '")).firstMatch, "two pages")
        choose("Webtoon", in: "View")
        try see(app.windows.images.matching(NSPredicate(format: "label BEGINSWITH 'Page '")).firstMatch, "webtoon")
        choose("Single page", in: "View")
        try see(app.windows.images.matching(NSPredicate(format: "label BEGINSWITH 'Page '")).firstMatch, "one page")
        key("z")
        try see(containing("Fit width"))
        // Esc leaves the full screen before it leaves the chapter.
        key("f")
        pause(2)
        key(.escape)
        pause(2)
        try see(app.windows.images.matching(NSPredicate(format: "label BEGINSWITH 'Page '")).firstMatch, "still reading")
        try closeReader()
    }

    func testProgressRefusedIsReportedAndSentAgain() async throws {
        try await setPosition("Alpha", "Chapter 2", page: 9, isRead: false)
        try launch()
        try openManga("Alpha")
        chapter("Chapter 2").click()
        try page(10, of: 20)
        try await rule("lastPageRead: $page", times: 100, fail: true)
        key(.space)
        try page(11, of: 20)
        key(.escape)
        try see(containing("Could not save the reading progress"), timeout: 40)
        let refused = try await position("Alpha", "Chapter 2")
        XCTAssertEqual(refused.page, 9)
        try await release()
        chapter("Chapter 2").click()
        try page(11, of: 20)
        try await eventually("sent again") { try await position("Alpha", "Chapter 2").page == 10 }
    }

    /// The last page must get to the server before the app ends.
    func testQuittingSavesThePage() async throws {
        try await setPosition("Alpha", "Chapter 2", page: 3, isRead: false)
        try launch()
        try openManga("Alpha")
        chapter("Chapter 2").click()
        try page(4, of: 20)
        key(.space)
        try page(5, of: 20)
        key("q", .command)
        XCTAssert(app.wait(for: .notRunning, timeout: Self.timeout))
        let saved = try await position("Alpha", "Chapter 2")
        XCTAssertEqual(saved, Position(page: 4, isRead: false))
    }
}
