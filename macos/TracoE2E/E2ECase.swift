import AppKit
import XCTest

/// A test in the interface, against the server prepared by `e2e.py`. Without that script it is skipped.
///
/// The app is told what to show and where the server is by arguments, which win over its preferences and are not
/// written to them.
@MainActor class E2ECase: XCTestCase {
    static let timeout: TimeInterval = 20
    let app = XCUIApplication()

    override func setUp() async throws {
        _ = try variable("SERVER")
        try await release()
    }

    override func tearDown() async throws {
        if app.state != .notRunning { app.terminate() }
        try await release()
    }

    func variable(_ name: String) throws -> String {
        guard let value = ProcessInfo.processInfo.environment["E2E_\(name)"] else { throw XCTSkip("run by macos/e2e.py") }
        return value
    }

    // MARK: The app

    func launch(_ section: String = "library", server: String = "PROXY", language: String = "en", _ more: [String] = []) throws {
        let address = server.hasPrefix("http") ? server : try variable(server)
        app.launchArguments = ["-section", section, "-server", address, "-serverUser", "", "-mode", "single", "-fit", "page", "-direction", "leftToRight", "-mangaStyles", "{}",
                               "-AppleLanguages", "(\(language))", "-AppleLocale", language == "en" ? "en_US" : "pt_BR",
                               "-ApplePersistenceIgnoreState", "YES"] + more
        app.launch()
        XCTAssert(app.windows.firstMatch.waitForExistence(timeout: Self.timeout))
    }

    func key(_ key: XCUIKeyboardKey, _ modifiers: XCUIElement.KeyModifierFlags = []) { app.typeKey(key, modifierFlags: modifiers) }
    @nonobjc func key(_ key: String, _ modifiers: XCUIElement.KeyModifierFlags = []) { app.typeKey(key, modifierFlags: modifiers) }

    /// For the panels and the full screen of the system, whose animations nothing announces.
    func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    /// Whatever has this name, of any kind: what SwiftUI makes of a view changes with the system.
    func named(_ name: String) -> XCUIElement { matching("label == %@ OR title == %@ OR value == %@", name, name, name) }
    func containing(_ text: String) -> XCUIElement { matching("label CONTAINS %@ OR title CONTAINS %@ OR value CONTAINS %@", text, text, text) }

    private func matching(_ format: String, _ values: String...) -> XCUIElement {
        app.windows.descendants(matching: .any).matching(NSPredicate(format: format, argumentArray: values)).firstMatch
    }

    func button(_ name: String) -> XCUIElement { app.windows.buttons.matching(NSPredicate(format: "label == %@ OR title == %@", name, name)).firstMatch }

    @discardableResult func see(_ element: XCUIElement, _ what: String = "", timeout: TimeInterval = timeout,
                                           file: StaticString = #filePath, line: UInt = #line) throws -> XCUIElement {
        if !element.waitForExistence(timeout: timeout) { try stop("not seen: \(what.isEmpty ? "\(element)" : what)", file, line) }
        return element
    }

    func gone(_ element: XCUIElement, file: StaticString = #filePath, line: UInt = #line) throws {
        if !element.waitForNonExistence(timeout: Self.timeout) { try stop("still there: \(element)", file, line) }
    }

    /// By an error: with `continueAfterFailure` off, an asynchronous test that fails never ends.
    private func stop(_ reason: String, _ file: StaticString, _ line: UInt) throws -> Never {
        XCTFail(reason, file: file, line: line)
        throw Failure(text: reason)
    }

    func click(_ name: String, file: StaticString = #filePath, line: UInt = #line) throws { try see(button(name), name, file: file, line: line).click() }

    /// Not by its shortcut, which the system may have taken for its own, as ⌘1 to change desktops.
    func choose(_ item: String, in menu: String) {
        app.menuBars.menuBarItems[menu].click()
        app.menuBars.menuItems[item].firstMatch.click()
    }

    // MARK: Moves of the scenarios

    func openManga(_ title: String) throws {
        try click(title)
        try see(containing("Chapter 1"), "the chapters of \(title)")
    }

    func chapter(_ name: String) -> XCUIElement { app.windows.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch }

    func page(_ page: Int, of count: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        try see(app.windows.images["Page \(page) of \(count)"], "page \(page) of \(count)", file: file, line: line)
    }

    /// Which of red, green and blue is in the middle of the page: the screen changes the exact color. Nil for none
    /// of them, as when nothing was drawn.
    func colorShown(_ page: Int, of count: Int) throws -> String? {
        let image = try XCTUnwrap(NSBitmapImageRep(data: app.windows.images["Page \(page) of \(count)"].screenshot().pngRepresentation))
        let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        let parts = [("red", color.redComponent), ("green", color.greenComponent), ("blue", color.blueComponent)].sorted { $0.1 > $1.1 }
        return parts[0].1 > parts[1].1 + 0.2 ? parts[0].0 : nil
    }

    /// Waits for the screen to show it.
    func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isTrue: () throws -> Bool) throws {
        let end = Date.now + Self.timeout
        while try !isTrue() {
            if Date.now > end { try stop("not seen: \(what)", file, line) }
            pause(0.2)
        }
    }

    func closeReader() throws {
        key(.escape)
        try gone(app.windows.images.matching(NSPredicate(format: "label BEGINSWITH 'Page'")).firstMatch)
    }

    /// Typed, some letters are lost with some keyboard layouts. What was copied before comes back.
    func paste(_ text: String) {
        let board = NSPasteboard.general
        let before = (board.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types { if let data = item.data(forType: type) { copy.setData(data, forType: type) } }
            return copy
        }
        board.clearContents()
        board.setString(text, forType: .string)
        app.typeKey("a", modifierFlags: .command)
        app.typeKey("v", modifierFlags: .command)
        pause(0.5)
        board.clearContents()
        board.writeObjects(before)
    }

    /// In the panel of the system, by its path.
    func choosePath(_ path: String) throws {
        pause(1)
        app.typeKey("g", modifierFlags: [.command, .shift])
        pause(1)
        paste(path)
        key(.return)
        pause(1)
        try see(app.descendants(matching: .button)["OKButton"].firstMatch, "the button of the panel").click()
    }

    func openFile(_ name: String) throws {
        key("o", .command)
        try choosePath(try variable("FILES") + "/" + name)
    }

    // MARK: The server

    /// Asked straight to the server, not through the proxy: the requests counted are those of the app.
    @discardableResult func query(_ query: String, _ variables: [String: Any] = [:]) async throws -> [String: Any] {
        let answer = try await post(try variable("SERVER") + "/api/graphql", ["query": query, "variables": variables])
        let values = try XCTUnwrap(answer as? [String: Any])
        if let errors = values["errors"] { throw Failure(text: "\(errors)") }
        return try XCTUnwrap(values["data"] as? [String: Any])
    }

    struct Failure: Error { let text: String }
    struct Position: Equatable { let page: Int, isRead: Bool }

    private func nodes(_ data: [String: Any], _ name: String) throws -> [[String: Any]] {
        try XCTUnwrap((data[name] as? [String: Any])?["nodes"] as? [[String: Any]])
    }

    private func found(_ manga: String, _ chapter: String) async throws -> [String: Any] {
        let id = try await id(of: manga)
        let data = try await query("query($id: Int!) { chapters(condition: { mangaId: $id }) { nodes { id name lastPageRead isRead } } }", ["id": id])
        return try XCTUnwrap(nodes(data, "chapters").first { $0["name"] as? String == chapter })
    }

    func id(of manga: String) async throws -> Int {
        let data = try await query("{ mangas { nodes { id title } } }")
        return try XCTUnwrap(nodes(data, "mangas").first { $0["title"] as? String == manga }?["id"] as? Int)
    }

    func position(_ manga: String, _ chapter: String) async throws -> Position {
        let found = try await found(manga, chapter)
        return Position(page: try XCTUnwrap(found["lastPageRead"] as? Int), isRead: try XCTUnwrap(found["isRead"] as? Bool))
    }

    func setPosition(_ manga: String, _ chapter: String, page: Int, isRead: Bool) async throws {
        let chapter = try await found(manga, chapter), id = try XCTUnwrap(chapter["id"])
        try await query("""
            mutation($id: Int!, $page: Int!, $read: Boolean!) {
              updateChapter(input: { id: $id, patch: { lastPageRead: $page, isRead: $read } }) { chapter { id } }
            }
            """, ["id": id, "page": page, "read": isRead])
    }

    func isInLibrary(_ manga: String) async throws -> Bool {
        let data = try await query("query($id: Int!) { manga(id: $id) { inLibrary } }", ["id": try await id(of: manga)])
        return try XCTUnwrap((data["manga"] as? [String: Any])?["inLibrary"] as? Bool)
    }

    func setInLibrary(_ manga: String, _ isIn: Bool) async throws {
        try await query("mutation($id: Int!, $in: Boolean!) { updateManga(input: { id: $id, patch: { inLibrary: $in } }) { manga { id } } }",
                        ["id": try await id(of: manga), "in": isIn])
    }

    /// When the library was last updated, in the clock of the server.
    func lastUpdate() async throws -> Int {
        let data = try await query("{ lastUpdateTimestamp { timestamp } }")
        return try XCTUnwrap(((data["lastUpdateTimestamp"] as? [String: Any])?["timestamp"] as? String).flatMap { Int($0) })
    }

    func categories() async throws -> [String] {
        try nodes(try await query("{ categories { nodes { id name } } }"), "categories").filter { $0["id"] as? Int != 0 }.compactMap { $0["name"] as? String }
    }

    /// Waits for the server to have it.
    func eventually(_ what: String, file: StaticString = #filePath, line: UInt = #line, _ isTrue: () async throws -> Bool) async throws {
        let end = Date.now + Self.timeout
        while Date.now < end {
            if try await isTrue() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("not on the server: \(what)", file: file, line: line)
    }

    // MARK: The proxy between them

    /// The next requests with this text fail, or are held until `release()`.
    func rule(_ text: String, times: Int = 1, fail: Bool = false, hold: Bool = false) async throws {
        try await post(try variable("CONTROL") + "/rule", ["text": text, "times": times, "fail": fail, "hold": hold])
    }

    func release() async throws { try await post(try variable("CONTROL") + "/release", [:]) }

    func received() async throws -> Int {
        let url = try XCTUnwrap(URL(string: try variable("CONTROL") + "/received"))
        return try JSONDecoder().decode(Int.self, from: try await URLSession.shared.data(from: url).0)
    }

    @discardableResult private func post(_ address: String, _ body: [String: Any]) async throws -> Any {
        var request = URLRequest(url: try XCTUnwrap(URL(string: address)))
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(for: request).0, options: .fragmentsAllowed)
    }
}
