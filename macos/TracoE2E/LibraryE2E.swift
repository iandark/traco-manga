import XCTest

/// The sections of the server, and the settings.
@MainActor final class LibraryE2E: E2ECase {
    func testSectionsAndSearch() throws {
        try launch()
        try see(button("Alpha"))
        key("f", .command)
        paste("bet")
        try gone(button("Alpha"))
        try see(button("Beta"))
        for (section, seen) in [("Files", "Open a comic"), ("Browse", "Sources"), ("Downloads", "No downloads in the queue"), ("Updates", "Check for new chapters"),
                                ("History", "Clear history"), ("Settings", "Appearance"), ("Library", "Beta")] {
            choose(section, in: "View")
            try see(named(seen), "\(seen) in \(section)")
        }
    }

    func testCategories() async throws {
        let name = "Shelf \(Int.random(in: 1000...9999))"
        try launch()
        try see(button("Alpha"))
        try click("Manage categories")
        let field = try see(app.sheets.textFields.firstMatch, "the name of the category")
        field.click()
        paste(name)
        key(.return)
        try await eventually("the category") { try await categories().contains(name) }
        try click("Close")
        try openManga("Alpha")
        try click("Categories")
        try see(app.sheets.checkBoxes[name], name).click()
        try click("Save")
        try gone(app.sheets.firstMatch)
        try click("Back")
        try see(containing("\(name)  1"), "the filter of the category").click()
        try gone(button("Beta"))
        try see(button("Alpha"))
        try click("Manage categories")
        try see(app.sheets.buttons["Delete category"].firstMatch).click()
        try await eventually("no category") { try await categories().isEmpty }
        try click("Close")
        try see(button("Beta"), "the filter is gone with its category")
    }

    func testMarkingAndFilteringChapters() async throws {
        try await setPosition("Beta", "Chapter 1", page: 0, isRead: false)
        try launch()
        try openManga("Beta")
        try click("Mark as read")
        try await eventually("read") { try await position("Beta", "Chapter 1").isRead }
        named("Unread only").click()
        try gone(chapter("Chapter 1"))
        named("Unread only").click()
        try click("Mark as unread")
        try await eventually("unread") { try await !position("Beta", "Chapter 1").isRead }
        try click("Tracking")
        try see(containing("No service connected"))
        try click("Close")
    }

    func testHistoryResumesAndForgets() async throws {
        try await setPosition("Beta", "Chapter 1", page: 1, isRead: false)
        try launch("history")
        try see(chapter("Beta"), "Beta in the history").click()
        try page(2, of: 3)
        try closeReader()
        let entries = app.windows.buttons.matching(NSPredicate(format: "label == 'Remove from history'"))
        try see(entries.firstMatch)
        let count = entries.count, before = try await position("Beta", "Chapter 1")
        entries.firstMatch.click()
        try gone(entries.element(boundBy: count - 1))
        let after = try await position("Beta", "Chapter 1")
        XCTAssertEqual(before, after, "only the list forgets")
    }

    func testUpdatesAndDownloads() async throws {
        try await setPosition("Beta", "Chapter 1", page: 0, isRead: false)
        try launch("updates")
        try see(button("Check for new chapters"))
        let before = try await lastUpdate()
        key("r", .command)
        try await eventually("the update") { try await lastUpdate() > before }
        choose("Library", in: "View")
        try openManga("Beta")
        // The chapters of the local source are already on disk: the server takes the request and drops it.
        app.windows.menuButtons["Download chapters"].firstMatch.click()
        app.windows.menuItems["Next chapter"].firstMatch.click()
        try see(containing("queued for download"))
    }

    func testBrowsingTheLocalSourceAndAdding() async throws {
        try await setInLibrary("Delta", false)
        try launch("browse")
        try see(named("No sources"))
        try see(app.windows.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Local source'")).firstMatch, "the local source").click()
        try openManga("Delta")
        try click("Add to library")
        try see(button("In library"))
        let added = try await isInLibrary("Delta")
        XCTAssert(added)
        try await setInLibrary("Delta", false)
    }

    func testBackupIsCreatedAndRestored() async throws {
        try await setPosition("Alpha", "Chapter 2", page: 7, isRead: true)
        let name = "e2e-\(Int.random(in: 1000...9999)).tachibk"
        try launch()
        try see(button("Alpha"))
        key(",", .command)
        try see(button("Create backup"))
        try click("Create backup")
        pause(1)
        // The panel starts on the name.
        paste(name)
        try choosePath(variable("FILES"))
        try see(containing("Backup saved"), timeout: 60)

        // What the backup has and the server no longer does.
        try await setPosition("Alpha", "Chapter 2", page: 0, isRead: false)
        try await setInLibrary("Beta", false)
        try click("Restore backup")
        try choosePath(variable("FILES") + "/" + name)
        try see(containing("Restore “\(name)”?"))
        try click("Restore")
        try see(containing("Backup restored"), timeout: 90)
        let restored = try await position("Alpha", "Chapter 2"), isBack = try await isInLibrary("Beta")
        XCTAssert(restored.isRead && isBack)
    }

    func testASettingRefusedGoesBack() async throws {
        func isOn() async throws -> Bool? { (try await query("{ settings { downloadAsCbz } }")["settings"] as? [String: Any])?["downloadAsCbz"] as? Bool }
        try launch()
        try see(button("Alpha"))
        key(",", .command)
        let toggle = try see(app.windows.switches.matching(NSPredicate(format: "label BEGINSWITH 'Save as CBZ'")).firstMatch, "the setting")
        let before = try await isOn()
        try await rule("setSettings", fail: true)
        toggle.click()
        try see(containing("Error saving"))
        let refused = try await isOn()
        XCTAssertEqual(refused, before)
        XCTAssertEqual(toggle.value as? String ?? "\(toggle.value ?? "")", before == true ? "1" : "0", "shown as the server has it")
        toggle.click()
        try await eventually("the setting") { try await isOn() != before }
        toggle.click()
        try await eventually("the setting back") { try await isOn() == before }
    }

    func testAServerThatDoesNotAnswerIsExplained() throws {
        try launch(server: "http://127.0.0.1:9")
        try see(button("Try again"), timeout: 60)
        // What does not need it goes on.
        choose("Files", in: "View")
        try see(named("Open a comic"))
    }
}
