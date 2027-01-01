import AppKit
import SwiftUI
import Testing
@testable import Traco

/// What each screen shows and does, against a server that keeps what it is told.
@MainActor struct ModelTests {
    private struct Unexpected: Error {}
    private let fake: FakeServer
    private let state = State()
    private let preferences: Preferences
    private let suite = "model-tests-\(UUID().uuidString)"

    /// What the server has.
    @MainActor private final class State {
        /// Manga → chapters, of which these are read and these are downloaded.
        var library: Set<Int> = [1, 2, 3]
        var categories = [10: "One", 20: "Two"]
        var categoryOf = [1: 10, 2: 20]
        var read: Set<Int> = [1]
        var downloaded: Set<Int> = [2]
        var history: [(chapter: Int, manga: Int, at: Int)] = []
        /// Mutations, in order, with what they were about.
        var changes: [String] = []
        /// Names of the mutations that fail.
        var refused: Set<String> = []
        var answers: [String: Any] = [:]
        var requests = 0
    }

    init() async throws {
        fake = try await FakeServer()
        preferences = Preferences(defaults: try #require(UserDefaults(suiteName: suite)))
    }

    private func app(_ section: AppSection = .library) async throws -> AppModel {
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        preferences.section = section
        preferences.languages = ["en", "pt-BR"]
        let server = try await fake.connected(), state = state
        fake.respond = { Self.answer($0, state) }
        return AppModel(preferences: preferences, server: server)
    }

    private static let titles = [1: "Akira", 2: "Berserk", 3: "Ação", 4: "Dororo"]

    private static func reference(_ id: Int) -> [String: Any] { ["id": id, "title": titles[id] ?? "?", "thumbnailUrl": NSNull(), "inLibraryAt": "0"] }

    private static func chapter(_ id: Int, _ state: State) -> [String: Any] {
        ["id": id, "name": "Chapter \(id)", "sourceOrder": id, "uploadDate": "0", "scanlator": NSNull(), "isRead": state.read.contains(id),
         "isBookmarked": false, "isDownloaded": state.downloaded.contains(id), "lastPageRead": 0]
    }

    private static func answer(_ request: String, _ state: State) -> String {
        let body = request.components(separatedBy: "\r\n\r\n").dropFirst().joined(separator: "\r\n\r\n")
        guard let sent = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any], let query = sent["query"] as? String else { return "" }
        let variables = sent["variables"] as? [String: Any] ?? [:]
        state.requests += 1
        func reply(_ data: [String: Any]) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: ["data": data]), as: UTF8.self) }
        let mutation = query.contains("mutation") ? query.firstMatch(of: /\{\s*(\w+)\(/).map { String($0.1) } : nil
        if let mutation {
            if state.refused.contains(mutation) { return #"{"errors":[{"message":"no luck"}]}"# }
            if let answer = state.answers[mutation] { return reply([mutation: answer]) }
            let ids = variables["ids"] as? [Int] ?? []
            switch mutation {
            case "updateManga":
                let id = variables["id"] as! Int, isIn = variables["v"] as! Bool
                if isIn { state.library.insert(id) } else { state.library.remove(id) }
                state.changes.append("library \(id) \(isIn)")
            case "updateChapters":
                let isRead = variables["read"] as! Bool
                if isRead { state.read.formUnion(ids) } else { state.read.subtract(ids) }
                state.changes.append("read \(ids) \(isRead)")
                return reply([mutation: ["chapters": ids.map { ["id": $0, "isRead": isRead, "lastPageRead": 0, "pageCount": 3] }]])
            case "updateMangaCategories":
                state.changes.append("categories +\((variables["add"] as! [Int]).sorted()) -\((variables["remove"] as! [Int]).sorted())")
            case "deleteDownloadedChapters":
                state.downloaded.subtract(ids)
                fallthrough
            default: state.changes.append(ids.isEmpty ? mutation : "\(mutation) \(ids)")
            }
            return reply([mutation: ["clientMutationId": NSNull()]])
        }
        for (text, answer) in state.answers where query.contains(text) { return reply(answer as! [String: Any]) }
        let categories = state.categories.map { ["id": $0, "name": $1, "order": $0, "default": false] as [String: Any] }
            + [["id": 0, "name": "Default", "order": 0, "default": true]]
        if query.contains("mangas(condition") {
            return reply(["categories": ["nodes": categories], "mangas": ["nodes": state.library.sorted().map { id in
                reference(id).merging(["unreadCount": 1, "downloadCount": 0, "categories": ["nodes": [["id": state.categoryOf[id] ?? 0]]],
                                       "source": ["displayName": "S"]]) { $1 }
            }]])
        }
        if query.contains("lastReadAt") {
            return reply(["chapters": ["nodes": state.history.map {
                chapter($0.chapter, state).merging(["lastReadAt": "\($0.at)", "manga": reference($0.manga)]) { $1 }
            }]])
        }
        if query.contains("orderBy: SOURCE_ORDER") {
            let id = variables["id"] as! Int
            return reply(["manga": reference(id).merging(["author": "A", "artist": NSNull(), "description": NSNull(), "genre": [], "status": "ONGOING",
                                                           "realUrl": NSNull(), "inLibrary": state.library.contains(id), "source": NSNull()]) { $1 },
                          "chapters": ["nodes": (1...4).map { chapter($0, state) }]])
        }
        if query.contains("categories") { return reply(["categories": ["nodes": categories]]) }
        return reply([:])
    }

    // MARK: Library

    @Test func theLibraryIsFilteredByTitleAndCategory() async throws {
        let library = try await app().library
        await library.load()
        #expect(library.filters.map(\.name).count == 4 && library.filters.map(\.count) == [3, 1, 1, 1])
        library.search = " acao "
        #expect(library.shown.map(\.id) == [3], "without accents, case or spaces around")
        library.search = ""
        library.filter = .category(20)
        #expect(library.shown.map(\.title) == ["Berserk"])
        library.filter = .uncategorized
        #expect(library.shown.map(\.id) == [3])
        library.filter = .category(20)
        library.search = "akira"
        #expect(library.shown.isEmpty)
    }

    @Test func aCategoryThatIsGoneIsNotFiltered() async throws {
        let library = try await app().library
        await library.load()
        library.filter = .category(20)
        state.categories[20] = nil
        await library.load()
        #expect(library.filter == .all)
        state.categories = [:]
        await library.load()
        #expect(library.filters.isEmpty && library.shown.count == 3)
    }

    /// What was loaded stays when it cannot load again.
    @Test func aFailureKeepsTheList() async throws {
        let library = try await app().library
        await library.load()
        fake.respond = { _ in #"{"errors":[{"message":"down"}]}"# }
        await library.load()
        guard case .loaded = library.loading else { throw Unexpected() }
        #expect(library.shown.count == 3)
        library.clear()
        await library.load()
        guard case .failed(let reason) = library.loading else { throw Unexpected() }
        #expect(reason == "down" && library.shown.isEmpty)
    }

    // MARK: Details

    private func details(_ model: AppModel, _ id: Int = 1) async -> DetailsModel {
        let details = model.details(of: MangaLink(id: id, title: "m"))
        await details.load()
        return details
    }

    @Test func chaptersAreFilteredAndOrdered() async throws {
        let details = await details(try await app())
        #expect(details.shown.map(\.id) == [4, 3, 2, 1] && details.next == 1)
        details.isNewestFirst = false
        details.showsOnlyUnread = true
        #expect(details.shown.map(\.id) == [2, 3, 4])
        #expect(details.unreadBefore(details.chapters[3]) == [2, 3])
        await details.setRead([2, 3, 4], true)
        #expect(details.shown.isEmpty && details.next == 0, "to read again")
        #expect(state.changes == ["read [2, 3, 4] true"])
    }

    @Test func aRefusedMarkIsReportedAndChangesNothing() async throws {
        let model = try await app(), details = await details(model)
        state.refused = ["updateChapters"]
        await details.setRead([2], true)
        #expect(details.chapters.filter(\.isRead).map(\.id) == [1])
        #expect(model.notices.text?.contains("no luck") == true)
    }

    @Test func addingToTheLibraryAsksForTheCategories() async throws {
        let model = try await app(), details = await details(model)
        #expect(await !details.toggleLibrary() && details.manga?.inLibrary == false)
        #expect(model.library.ids == [2, 3], "the library loads again")
        #expect(await details.toggleLibrary() && details.manga?.inLibrary == true)
        _ = await details.toggleLibrary()
        state.categories = [:]
        #expect(await !details.toggleLibrary(), "nothing to choose from")
        state.refused = ["updateManga"]
        #expect(await !details.toggleLibrary() && details.manga?.inLibrary == true)
    }

    /// The second click of two fast ones asks for nothing, and what is shown is what the server has.
    @Test func theLibraryChangesOnceAtATime() async throws {
        let model = try await app(), details = await details(model)
        async let first = details.toggleLibrary()
        async let second = details.toggleLibrary()
        _ = await (first, second)
        #expect(state.changes == ["library 1 false"] && details.manga?.inLibrary == false && !details.isChangingLibrary)
    }

    /// The answer to what was asked before the change has the manga as it was.
    @Test func aLateAnswerDoesNotUndoTheLibrary() async throws {
        let model = try await app(), details = await details(model)
        for isIn in [false, true] {
            state.read.formUnion(isIn ? [3] : [2])
            fake.hold("orderBy: SOURCE_ORDER")
            let loading = Task { await details.load() }
            await fake.waitForHeld()
            _ = await details.toggleLibrary()
            fake.letGo()
            await loading.value
            #expect(details.manga?.inLibrary == isIn && state.library.contains(1) == isIn)
            #expect(details.chapters.filter(\.isRead).map(\.id) == (isIn ? [1, 2, 3] : [1, 2]), "the rest of the answer is used")
        }
    }

    @Test func aLateAnswerDoesNotUndoTheChapters() async throws {
        let model = try await app(), details = await details(model)
        func during(_ change: () async -> Void) async {
            fake.hold("orderBy: SOURCE_ORDER")
            let loading = Task { await details.load() }
            await fake.waitForHeld()
            await change()
            fake.letGo()
            await loading.value
        }
        await during {
            await details.setRead([2, 3], true)
            await details.setRead([1, 3], false)
            await details.deleteDownload(2)
        }
        #expect(details.chapters.filter(\.isRead).map(\.id) == [2] && !details.chapters.contains(where: \.isDownloaded))
        // What the server refuses is not shown.
        state.refused = ["updateChapters"]
        await during { await details.setRead([4], true) }
        #expect(details.chapters.filter(\.isRead).map(\.id) == [2])
        // Changed elsewhere since: only the answers to what was asked before are corrected.
        state.read = [4]
        await details.load()
        #expect(details.chapters.filter(\.isRead).map(\.id) == [4])
    }

    @Test func aDownloadWaitsForTheChangeOfTheLibrary() async throws {
        let model = try await app(), details = await details(model)
        fake.hold("updateManga(")
        let removing = Task { await details.toggleLibrary() }
        await fake.waitForHeld()
        let downloads = [3, 4].map { chapter in Task { await details.download([chapter]) } }
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.changes == ["library 1 false"])
        fake.letGo()
        #expect(await !removing.value)
        for download in downloads { await download.value }
        #expect(state.changes.filter { $0.hasPrefix("library") } == ["library 1 false", "library 1 true"], "added once")
        #expect(state.changes.count == 4 && details.manga?.inLibrary == true && state.library.contains(1))
    }

    @Test func downloadsStartFromTheNextToRead() async throws {
        let model = try await app(), details = await details(model)
        await details.downloadUnread(1)
        await details.downloadUnread()
        #expect(state.changes == ["enqueueChapterDownloads [3]", "enqueueChapterDownloads [3, 4]"], "1 is read and 2 is downloaded")
        state.changes = []
        state.read = [1, 2, 3, 4]
        await details.load()
        await details.downloadUnread(5)
        #expect(state.changes.isEmpty && model.notices.text != nil)
    }

    /// The library is how what is downloaded is found again.
    @Test func aDownloadAddsTheMangaToTheLibraryFirst() async throws {
        let model = try await app(), details = await details(model, 4)
        // Outside the library, its chapters come from the source.
        #expect(state.changes == ["fetchMangaAndChapters"])
        state.changes = []
        state.refused = ["updateManga"]
        await details.download([3])
        #expect(state.changes.isEmpty, "not added: not downloaded")
        state.refused = ["enqueueChapterDownloads"]
        await details.download([3])
        #expect(state.changes == ["library 4 true"] && details.manga?.inLibrary == true)
        #expect(model.notices.text?.contains("no luck") == true && model.library.ids.contains(4))
        state.refused = []
        await details.download([3])
        #expect(state.changes == ["library 4 true", "enqueueChapterDownloads [3]"], "not added again")
    }

    @Test func aDownloadIsDeleted() async throws {
        let model = try await app(), details = await details(model)
        state.refused = ["deleteDownloadedChapters"]
        await details.deleteDownload(2)
        #expect(details.chapters[1].isDownloaded)
        state.refused = []
        await details.deleteDownload(2)
        #expect(!details.chapters[1].isDownloaded && state.changes == ["deleteDownloadedChapters [2]"])
    }

    // MARK: History

    @Test func theHistoryIsByDayAndForgets() async throws {
        let now = Int(Date.now.timeIntervalSince1970), model = try await app(), history = model.history
        state.history = [(1, 1, now - 10), (2, 2, now - 20), (3, 3, now - 3 * 86400)]
        await history.load()
        #expect(history.days.map { $0.entries.count }.reduce(0, +) == 3 && history.days.map(\.day) == history.days.map(\.day).sorted(by: >))
        #expect(history.days.last?.entries.map(\.id) == [3])
        history.remove(history.entries[0])
        #expect(history.entries.map(\.id) == [2, 3])
        await history.load()
        #expect(history.entries.map(\.id) == [2, 3], "also after loading again")
        history.removeAll()
        await history.load()
        #expect(history.entries.isEmpty)
        state.history.insert((4, 1, now + 60), at: 0)
        await history.load()
        #expect(history.entries.map(\.chapter.id) == [4], "read again since")
    }

    // MARK: Updates and downloads

    private func updates(_ ids: [Int]) {
        let now = Int(Date.now.timeIntervalSince1970)
        state.answers["inLibrary: { equalTo"] = ["chapters": ["nodes": ids.map {
            Self.chapter($0, state).merging(["fetchedAt": "\(now - $0 * 86400)", "manga": Self.reference(1)]) { $1 }
        }]]
        state.answers["orderByType: ASC, first: 1"] = [String: Any]()
    }

    @Test func updatesAreByDayAndDownloadOnce() async throws {
        let model = try await app(.updates), updates = model.updates
        self.updates([1, 2, 3])
        await updates.load()
        #expect(updates.days.map { $0.entries.map(\.id) } == [[1], [2], [3]])
        async let first: Void = updates.download(updates.entries[0])
        async let second: Void = updates.download(updates.entries[0])
        _ = await (first, second)
        #expect(state.changes == ["enqueueChapterDownloads [1]"] && updates.queued == [1])
        state.refused = ["enqueueChapterDownloads"]
        await updates.download(updates.entries[2])
        #expect(updates.queued == [1], "it can be asked for again")
    }

    @Test func anUpdateReloadsWhatIsShown() async throws {
        let model = try await app(.updates)
        updates([])
        await model.updates.load()
        state.answers["libraryUpdateStatus"] = ["libraryUpdateStatus": ["jobsInfo": ["isRunning": false, "finishedJobs": 3, "totalJobs": 3, "skippedMangasCount": 0]]]
        state.answers["updateLibrary"] = ["updateStatus": ["jobsInfo": ["isRunning": true]]]
        updates([5])
        await model.updates.update()
        try await wait { !model.updates.isUpdating && !model.updates.entries.isEmpty }
        #expect(model.updates.entries.map(\.id) == [5] && model.notices.text != nil)
        state.refused = ["updateLibrary"]
        await model.updates.update()
        #expect(!model.updates.isUpdating && model.notices.text?.contains("no luck") == true)
    }

    private func queue(_ count: Int) {
        state.answers["downloadStatus"] = ["downloadStatus": ["state": "STOPPED", "queue": (0..<count).map {
            ["progress": 0.5, "state": $0 == 0 ? "FINISHED" : "QUEUED", "tries": 0, "chapter": ["id": $0, "name": "c"], "manga": Self.reference(1)] as [String: Any]
        }]]
    }

    /// Asked only while it is on the screen; what left the queue changes the other lists.
    @Test func theQueueIsFollowedWhileItIsShown() async throws {
        let model = try await app(.downloads), downloads = model.downloads
        await model.library.load()
        queue(3)
        let watching = Task { await downloads.watch() }
        try await wait { downloads.downloads?.queue.count == 3 }
        #expect(downloads.downloads?.pendingCount == 2 && downloads.downloads?.isRunning == false)
        state.library = [1]
        queue(1)
        try await wait { downloads.downloads?.queue.count == 1 && model.library.content.mangas.count == 1 }
        watching.cancel()
        await watching.value
        let requests = state.requests
        try await Task.sleep(for: .seconds(1.2))
        #expect(state.requests == requests)
        await downloads.act { try await $0.dequeueDownloads([7]) }
        #expect(state.changes == ["dequeueChapterDownloads [7]"])
        state.refused = ["clearDownloader"]
        await downloads.act { try await $0.clearDownloads() }
        #expect(model.notices.text?.contains("no luck") == true)
    }

    // MARK: Sources and extensions

    private func source(_ id: String, _ lang: String, isAdult: Bool = false) -> [String: Any] {
        ["id": id, "lang": lang, "displayName": "S\(id)", "iconUrl": NSNull(), "isNsfw": isAdult, "supportsLatest": true]
    }

    @Test func sourcesOfTheLanguagesChosen() async throws {
        let model = try await app(.browse), sources = model.sources
        state.answers["{ sources {"] = ["sources": ["nodes": [source("3", "pt-BR"), source("2", "en"), source("4", "fr"), source("5", "all"),
                                                               source("6", "en", isAdult: true), source("0", "localsourcelang")]]]
        await sources.load()
        #expect(sources.sources.first?.isLocal == true && sources.groups.first?.sources.map(\.id) == ["0"])
        #expect(Set(sources.groups.flatMap(\.sources).map(\.id)) == ["0", "2", "3", "5"])
        #expect(Set(sources.searched.map(\.id)) == ["2", "3", "5", "6"], "the search holds back the 18+ ones by itself")
        sources.showsAdult = true
        sources.languages = ["fr"]
        #expect(Set(sources.groups.flatMap(\.sources).map(\.id)) == ["0", "4", "5"])
        #expect(preferences.languages == ["fr"] && preferences.showsAdult)
        #expect(sources.knownLanguages.first == "fr" && Set(sources.knownLanguages) == ["fr", "en", "pt-BR"])
        sources.search = "  "
        model.searchSources()
        #expect(model.path(of: .browse).isEmpty)
        sources.search = " x "
        model.searchSources()
        #expect(model.path(of: .browse) == [.search("x")])
    }

    private func item(_ name: String, _ lang: String = "en", isInstalled: Bool = false, hasUpdate: Bool = false) -> [String: Any] {
        ["pkgName": "pkg.\(name.lowercased())", "name": name, "lang": lang, "versionName": "1", "iconUrl": NSNull(), "isInstalled": isInstalled,
         "hasUpdate": hasUpdate, "isObsolete": false, "isNsfw": false]
    }

    @Test func extensionsAreGroupedAndFiltered() async throws {
        let model = try await app(.browse), extensions = model.sources.extensions
        state.answers["extensionStores"] = ["extensionStores": ["nodes": [["indexUrl": "https://a.test/index.min.json", "name": NSNull()]]]]
        state.answers["{ extensions {"] = ["extensions": ["nodes": []]]
        state.answers["fetchExtensions"] = ["extensions": [item("Beta"), item("Alpha", isInstalled: true, hasUpdate: true), item("Gama", "fr", isInstalled: true), item("Delta", "fr")]]
        await extensions.load()
        func groups() -> [[String]] { extensions.groups { $0.lang == "en" }.map { $0.extensions.map(\.name) } }
        #expect(groups() == [["Alpha"], ["Gama"], ["Beta"]], "an empty list is read from the repositories")
        extensions.filter = "PKG.B"
        #expect(groups() == [["Beta"]])
        extensions.filter = "nothing"
        #expect(groups().isEmpty)
    }

    @Test func anExtensionThatFailsStaysAsItWas() async throws {
        let model = try await app(.browse), extensions = model.sources.extensions
        state.answers["extensionStores"] = ["extensionStores": ["nodes": []]]
        state.answers["{ extensions {"] = ["extensions": ["nodes": [item("Alpha")]]]
        await extensions.load()
        state.refused = ["updateExtension"]
        #expect(await !extensions.change(extensions.extensions[0], .install))
        #expect(model.notices.text == "Alpha: no luck" && extensions.busy.isEmpty)
        state.refused = []
        #expect(await extensions.change(extensions.extensions[0], .install))
        #expect(state.changes == ["updateExtension"])
        state.refused = ["addExtensionStore"]
        await #expect(throws: (any Error).self) { try await extensions.changeStore("https://b.test", adding: true) }
    }

    /// The first page that fails is the screen; a later one is a notice, and what was found stays.
    @Test func aListThatFailsKeepsWhatItHas() async throws {
        let model = try await app(.browse)
        let source = try JSONDecoder().decode(Source.self, from: JSONSerialization.data(withJSONObject: source("2", "en")))
        let list = model.list(of: source, search: "")
        #expect(model.list(of: source, search: "") === list, "kept while it is open")
        state.refused = ["fetchSourceManga"]
        await list.load()
        guard case .failed("no luck") = list.loading else { throw Unexpected() }
        state.refused = []
        state.answers["fetchSourceManga"] = ["hasNextPage": true, "mangas": [["id": 1, "title": "a"], ["id": 2, "title": "b"]]]
        await list.load()
        #expect(list.mangas.map(\.id) == [1, 2])
        state.refused = ["fetchSourceManga"]
        list.shows(list.mangas[1])
        try await wait { model.notices.text?.contains("no luck") == true }
        #expect(list.mangas.count == 2 && !list.isLoadingMore)
        let requests = state.requests
        list.shows(list.mangas[1])
        try await Task.sleep(for: .milliseconds(100))
        #expect(state.requests == requests, "it ends there")
        state.refused = []
        list.search = " x "
        await list.searchTyped()
        #expect(list.list == .search("x"))
        await list.show(.latest)
        #expect(list.list == .latest && list.search.isEmpty)
    }

    @Test func aResultIsAddedToTheLibrary() async throws {
        let model = try await app(.browse)
        await model.library.load()
        let manga = try JSONDecoder().decode(SourceManga.self, from: Data(#"{"id":4,"title":"Dororo"}"#.utf8))
        state.refused = ["updateManga"]
        await model.addToLibrary(manga)
        #expect(!model.library.ids.contains(4) && model.notices.text?.contains("no luck") == true)
        state.refused = []
        await model.addToLibrary(manga)
        #expect(model.library.ids.contains(4) && model.notices.text?.contains("Dororo") == true)
    }

    // MARK: Navigation

    /// What is open over a section is kept until it is closed.
    @Test func modelsLastWhileTheyAreOpen() async throws {
        let model = try await app(), link = MangaLink(id: 1, title: "m")
        let details = model.details(of: link)
        model.open(.manga(link))
        model.section = .history
        #expect(model.path(of: .history).isEmpty && model.details(of: link) === details)
        model.setPath([], of: .library)
        #expect(model.details(of: link) !== details)
        #expect(preferences.section == .history)
    }

    @Test func findGoesToTheSearchOfTheSection() async throws {
        let model = try await app(.updates)
        model.find()
        #expect(model.section == .library && model.library.isSearching && !model.sources.isSearching)
        model.section = .browse
        model.open(.search("x"))
        model.find()
        #expect(model.section == .browse && model.path(of: .browse).isEmpty && model.sources.isSearching)
    }

    @Test func aChapterThatIsGoneIsReported() async throws {
        let model = try await app(.history)
        state.history = [(9, 1, 100)]
        await model.history.load()
        model.read(model.history.entries[0].chapter, of: model.history.entries[0].manga)
        #expect(!model.isBrowsing)
        try await wait { model.isBrowsing }
        #expect(model.notices.text != nil)
    }

    // MARK: Trackers

    @Test func whatIsSentToTheTrackers() async throws {
        let model = try await app(), api = try #require(model.server.api)
        var sent: [String: Any] = [:]
        fake.respond = { request in
            let body = request.components(separatedBy: "\r\n\r\n")[1]
            sent = (try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])?["variables"] as? [String: Any] ?? [:]
            let name = body.firstMatch(of: /\{\\n\s*(\w+)\(|\{ (\w+)\(/).map { String($0.1 ?? $0.2 ?? "") } ?? ""
            return #"{"data":{"\#(name)":{"clientMutationId":null}}}"#
        }
        // Only what changes: the rest stays as it is in the service.
        try await api.change(5, .status(2))
        #expect(sent as NSDictionary == ["id": 5, "status": 2])
        try await api.change(5, .score("8"))
        #expect(sent as NSDictionary == ["id": 5, "score": "8"])
        try await api.change(5, .chapter(3.5))
        #expect(sent as NSDictionary == ["id": 5, "ch": 3.5])
        try await api.bind(1, to: "99999999999", in: 2)
        #expect(sent as NSDictionary == ["m": 1, "t": 2, "r": "99999999999"])
        try await api.unbind(7)
        #expect(sent as NSDictionary == ["id": 7])
        try await api.logIn(to: 3, user: "me", password: "p\"w")
        #expect(sent as NSDictionary == ["id": 3, "u": "me", "p": "p\"w"])
        try await api.logIn(to: 3, callback: "http://127.0.0.1:1/callback/x?code=1")
        #expect(sent as NSDictionary == ["id": 3, "url": "http://127.0.0.1:1/callback/x?code=1"])
        try await api.logOut(of: 3)
        #expect(sent as NSDictionary == ["id": 3])
    }

    /// The address comes from the service.
    @Test func onlyWebPagesAreOpened() async throws {
        let model = try await app(), api = try #require(model.server.api)
        func record(_ url: String) -> [String: Any] {
            ["id": 1, "trackerId": 1, "title": "t", "status": 1, "lastChapterRead": 1.5, "totalChapters": 0, "displayScore": "-", "remoteUrl": url]
        }
        state.answers["trackRecords"] = ["trackRecords": ["nodes": ["https://a.test/1", "file:///etc/hosts", "javascript:1", ""].map(record)]]
        #expect(try await api.trackRecords(ofManga: 1).map { $0.webPage?.absoluteString } == ["https://a.test/1", nil, nil, nil])
        #expect(MangaTracking.name("Plan to read") != "" && MangaTracking.name("Something new") == "Something new")
    }

    /// What is removed while the history loads does not come back with the answer.
    @Test func whatIsForgottenWhileLoadingStaysForgotten() async throws {
        let now = Int(Date.now.timeIntervalSince1970), model = try await app(), history = model.history, state = state
        state.history = [(1, 1, now - 10), (2, 2, now - 20), (3, 3, now - 30)]
        await history.load()
        for (isAll, left) in [(false, [2, 3]), (true, [])] {
            // Between the question, whose filter was taken before, and the answer.
            fake.respond = { request in
                if request.contains("lastReadAt") { isAll ? history.removeAll() : history.remove(history.entries[0]) }
                return Self.answer(request, state)
            }
            await history.load()
            #expect(history.entries.map(\.id) == left)
        }
    }

    // MARK: Backup

    /// The restore of a server is not followed in another one, and is asked about when the first comes back.
    @Test func aRestoreStaysWithItsServer() async throws {
        let model = try await app(), other = try await FakeServer(), first = try #require(model.server.address)
        let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).tachibk")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let about = #"{"data":{"aboutServer":{"version":"v2"}}}"#
        var status = #"{"state":"RESTORING_MANGA","totalManga":2,"mangaProgress":1}"#, asked = 0, askedOther = 0
        fake.respond = {
            if $0.contains("restoreStatus") { asked += 1 }
            return $0.contains("aboutServer") ? about
                : $0.contains("validateBackup") ? #"{"data":{"validateBackup":{"missingSources":[],"missingTrackers":[]}}}"#
                : $0.contains("restoreBackup") ? #"{"data":{"restoreBackup":{"id":"1"}}}"# : #"{"data":{"restoreStatus":\#(status)}}"#
        }
        other.respond = {
            if $0.contains("estore") { askedOther += 1 }
            return about
        }
        let backup = model.backup
        backup.choose = { file }
        await backup.start()
        guard case .ready(let ready) = backup.state else { throw Unexpected() }
        let restoring = Task { await backup.restore(ready) }
        try await wait { asked > 0 }
        await model.use(try ServerAddress(typed: other.base, user: ""))
        #expect(!backup.isBusy && backup.unconfirmed == nil && model.notices.text != nil)
        model.server.start()
        try await wait { model.server.api != nil }
        await restoring.value
        #expect(askedOther == 0 && !backup.isBusy)

        await model.use(first)
        #expect(backup.unconfirmed == .started("1"))
        model.server.start()
        try await wait { model.server.api != nil }
        status = "null"
        await backup.start()
        guard case .ready = backup.state else { throw Unexpected() }
        #expect(backup.unconfirmed == nil)
    }

    /// The server is left and comes back, and another restore starts before the first one is answered.
    @Test(arguments: [#"{"data":{"restoreBackup":{"id":"1"}}}"#, #"{"errors":[{"message":"refused"}]}"#])
    func aLateAnswerIsNotAboutTheNewestRestore(late: String) async throws {
        let model = try await app(), other = try await FakeServer(), first = try #require(model.server.address), backup = model.backup
        let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).tachibk")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var status = #"{"state":"RESTORING_MANGA","totalManga":2,"mangaProgress":1}"#, sent = 0, asked = 0
        fake.respond = {
            if $0.contains("aboutServer") { return #"{"data":{"aboutServer":{"version":"v2"}}}"# }
            if $0.contains("validateBackup") { return #"{"data":{"validateBackup":{"missingSources":[],"missingTrackers":[]}}}"# }
            if $0.contains("restoreBackup") {
                sent += 1
                return sent == 1 ? late : #"{"data":{"restoreBackup":{"id":"2"}}}"#
            }
            asked += 1
            return #"{"data":{"restoreStatus":\#(status)}}"#
        }
        backup.choose = { file }
        await backup.start()
        guard case .ready(let ready) = backup.state else { throw Unexpected() }
        fake.hold("restoreBackup")
        let before = Task { await backup.restore(ready) }
        await fake.waitForHeld()
        await model.use(try ServerAddress(typed: other.base, user: ""))
        await model.use(first)
        model.server.start()
        try await wait { model.server.api != nil }
        await backup.start()
        guard case .unsure = backup.state else { throw Unexpected() }
        await backup.startAnyway()
        guard case .ready(let again) = backup.state else { throw Unexpected() }
        let newest = Task { await backup.restore(again) }
        try await wait { asked > 0 }
        fake.letGo()
        await before.value
        #expect(backup.unconfirmed == .started("2") && backup.isBusy)
        status = "null"
        await newest.value
        #expect(backup.unconfirmed == nil && !backup.isBusy)
    }

    /// The file is chosen, and the server changes before it is confirmed.
    @Test func aBackupChosenForAnotherServerIsDropped() async throws {
        let model = try await app(), other = try await FakeServer(), address = try ServerAddress(typed: other.base, user: "")
        model.backup.choose = {
            await model.use(address)
            return URL(filePath: "/nowhere")
        }
        await model.backup.start()
        #expect(!model.backup.isBusy && model.notices.text == nil)
    }

    @Test func aRestoreThatFailsIsOver() async throws {
        let model = try await app()
        let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).tachibk")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let backup = BackupModel(server: model.server, notices: model.notices, interval: .milliseconds(1)) { Issue.record("restored") }
        backup.choose = { file }
        for status in [#"{"state":"FAILURE","totalManga":2,"mangaProgress":1}"#, "null"] {
            fake.respond = {
                $0.contains("validateBackup") ? #"{"data":{"validateBackup":{"missingSources":[],"missingTrackers":[{"name":"T"}]}}}"#
                    : $0.contains("restoreBackup") ? #"{"data":{"restoreBackup":{"id":"1"}}}"# : #"{"data":{"restoreStatus":\#(status)}}"#
            }
            await backup.start()
            guard case .ready(let ready) = backup.state else { throw Unexpected() }
            #expect(ready.missingTrackers == ["T"])
            await backup.restore(ready)
            #expect(backup.unconfirmed == nil && !backup.isBusy && model.notices.text != nil)
        }
        // A file that is not a backup, or that is gone, does not get to be confirmed.
        fake.respond = { _ in #"{"errors":[{"message":"bad file\n\tat a.b"}]}"# }
        await backup.start()
        #expect(!backup.isBusy && model.notices.text?.contains("bad file") == true && model.notices.text?.contains("a.b") == false)
        try FileManager.default.removeItem(at: file)
        await backup.start()
        #expect(!backup.isBusy)
        await backup.create(at: file)
        #expect(!FileManager.default.fileExists(atPath: file.path) && !backup.isCreating)
    }

    // MARK: Preferences and texts

    @Test func theStyleOfAMangaIsOfItsServer() throws {
        func manga(_ genres: [String]) throws -> Manga {
            try JSONDecoder().decode(Manga.self, from: JSONSerialization.data(withJSONObject: ["id": 1, "title": "m", "genre": genres, "status": "", "inLibrary": true]))
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        #expect(preferences.style(of: try manga(["Action"]), on: "") == (.single, .rightToLeft))
        #expect(preferences.style(of: try manga(["Webtoons"]), on: "") == (.webtoon, .leftToRight))
        preferences.setStyle(.double, .leftToRight, of: try manga([]), on: "")
        #expect(preferences.style(of: try manga(["Webtoons"]), on: "") == (.double, .leftToRight))
        #expect(preferences.style(of: try manga(["Webtoons"]), on: "https://other") == (.webtoon, .leftToRight))
    }

    @Test func preferencesThatAreNotValidAreIgnored() {
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        for key in ["section", "mode", "fit", "direction"] { preferences.defaults.set("nothing", forKey: key) }
        preferences.defaults.set(1e9, forKey: "webtoonWidth")
        preferences.defaults.set("http://example.com", forKey: "server")
        #expect(preferences.section == .files && preferences.mode == .single && preferences.fit == .page && preferences.direction == .leftToRight)
        #expect(preferences.webtoonWidth == Preferences.webtoonWidths.upperBound)
        #expect(preferences.server == nil, "HTTP to another computer is not used, even if it is written there")
    }

    @Test func everyFailureHasAReason() {
        let errors: [Traco.DecoderError] = [.damaged, .password, .noPage, .empty, .unrecognizedFormat, .tooManyImages, .tooManyEntries, .tooLargeExtracted, .tooBig,
                                      .cannotWrite, .stopped, .tooSlow]
        #expect(Set(errors.map(\.text)).count == errors.count && errors.allSatisfy { !$0.text.isEmpty })
        #expect(reason(APIError(message: "x")) == "x" && reason(Traco.DecoderError.password) == Traco.DecoderError.password.text)
        #expect(reason(CocoaError(.fileNoSuchFile)) == Traco.DecoderError.damaged.text)
    }

    /// The settings are a section, but the app opens again where it was before them.
    /// With the library as the last section, which the window shows before the file arrives.
    @Test(arguments: [true, false]) func theServerWaitsForTheFileOfTheLaunch(hasFile: Bool) async throws {
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        preferences.section = .library
        fake.respond = { [state] in Self.answer($0, state) }
        let model = AppModel(preferences: preferences, server: Server(address: try ServerAddress(typed: fake.base, user: "")))
        model.server.isOnHold = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: MainView(model: model))
        window.orderFrontRegardless()
        func isStopped() -> Bool { if case .stopped = model.server.state { true } else { false } }
        try await Task.sleep(for: .milliseconds(300))
        #expect(isStopped(), "still launching")
        if hasFile { model.open(URL(filePath: "/nowhere/book.cbz")) }
        model.launched()
        try await Task.sleep(for: .milliseconds(500))
        #expect(isStopped() == hasFile)
        // Out of the file is the library, which needs it.
        model.close()
        try await Task.sleep(for: .milliseconds(300))
        #expect(!isStopped())
        await model.server.stop()
    }

    /// SwiftUI draws the section when told that the state will change, and it asks for the server again.
    @Test func theServerStartsOnceWhenAskedWhileItsStateChanges() async throws {
        let fake = try await FakeServer()
        var asked = 0, again = 0
        fake.respond = { _ in asked += 1; return #"{"data":{"aboutServer":{"version":"v2"}}}"# }
        let server = Server(address: try ServerAddress(typed: fake.base, user: ""))
        withObservationTracking { _ = server.state } onChange: {
            MainActor.assumeIsolated {
                again += 1
                // Without end if each one started another.
                if again == 1 { server.start() }
            }
        }
        server.start()
        try await wait { server.api != nil }
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked == 1 && again == 1)
    }

    @Test func theSettingsAreNotWhereTheAppOpens() async throws {
        let model = try await app()
        model.section = .history
        model.section = .settings
        #expect(model.preferences.section == .history)
        model.section = .downloads
        #expect(model.preferences.section == .downloads)
    }

    @Test func backLeavesOneScreenAtATime() async throws {
        let model = try await app()
        let first = Destination.manga(MangaLink(id: 1, title: "A")), second = Destination.search("b")
        model.open(first)
        model.open(second)
        model.back()
        #expect(model.path(of: .library) == [first])
        model.back()
        model.back()
        #expect(model.path(of: .library).isEmpty)
    }

    @Test func themesHaveTheirColors() {
        func window(_ palette: Palette, _ appearance: NSAppearance.Name) -> NSColor? {
            var color: NSColor?
            NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance { color = palette.window.usingColorSpace(.sRGB) }
            return color
        }
        // Light and dark, of each theme, each its own.
        let windows = Palette.Name.allCases.flatMap { [window($0.colors, .aqua), window($0.colors, .darkAqua)] }
        #expect(Set(windows).count == 2 * Palette.Name.allCases.count && !windows.contains(nil))
        // The pages have the same behind them in every one.
        #expect(Palette.Name.allCases.allSatisfy { window($0.colors.forReader, .aqua) == window($0.colors.forReader, .darkAqua) })
        #expect(Language.name("all") != "all" && Language.name("fr").first?.isUppercase == true && Language.name("zz-nothing") != "")
        #expect(Language.initial.contains("en"))
    }
}
