import XCTest

/// Files of the computer: no server, no Java, no network.
@MainActor final class FilesE2E: E2ECase {
    func testComicRemembersThePageAndAsksNothingOfTheServer() async throws {
        let before = try await received()
        try launch("files")
        try openFile("sample.cbz")
        try page(1, of: 2)
        key(.space)
        try page(2, of: 2)
        try closeReader()
        try see(named("Open a comic"))
        try openFile("sample.cbz")
        try page(2, of: 2)
        key(.home)
        try page(1, of: 2)
        try closeReader()
        let after = try await received()
        XCTAssertEqual(before, after, "a local file is read without the server")
    }

    func testPDFAndFolderInNaturalOrder() throws {
        try launch("files")
        try openFile("simple.pdf")
        try page(1, of: 2)
        key(.end)
        try page(2, of: 2)
        try closeReader()
        // 1, 2 and 10, each of its color: by name, 10 would come before 2.
        try openFile("images")
        for (number, color) in [(1, "green"), (2, "blue"), (3, "red")] {
            try page(number, of: 3)
            try eventually("page \(number) is \(color)") { try colorShown(number, of: 3) == color }
            key(.space)
        }
        try closeReader()
    }

    func testBrokenFileIsExplainedAndClosed() throws {
        try launch("files")
        try openFile("broken.pdf")
        try see(containing("Could not open the file"))
        try click("Close")
        try see(named("Open a comic"))
        // And the next one still opens.
        try openFile("sample.cbz")
        try see(app.windows.images.matching(NSPredicate(format: "label ENDSWITH 'of 2'")).firstMatch)
    }

    func testInPortuguese() throws {
        try launch("files", language: "pt-BR")
        try openFile("simple.pdf")
        try see(app.windows.images["Página 1 de 2"])
    }
}
