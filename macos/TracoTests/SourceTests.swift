import Foundation
import Testing
@testable import Traco

/// The cases of src/api.rs, search.rs, source.rs, updates.rs, settings.rs and tracking.rs.
@MainActor struct SourceTests {
    private struct Down: LocalizedError { var errorDescription: String? { "down" } }

    private func answering(_ answer: String) async throws -> FakeServer {
        let server = try await FakeServer()
        server.answers = [answer]
        return server
    }

    private func mangas(_ ids: [Int]) throws -> [SourceManga] {
        try JSONDecoder().decode([SourceManga].self, from: Data("[\(ids.map { #"{"id":\#($0),"title":"m"}"# }.joined(separator: ","))]".utf8))
    }

    private func wait(until isDone: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(20)
        while !isDone(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
        try #require(isDone())
    }

    /// A server already running, as another one.
    private func connected(_ fake: FakeServer) async throws -> Server {
        fake.answers = [#"{"data":{"aboutServer":{"version":"v2"}}}"#]
        let server = Server(address: try ServerAddress(typed: fake.base, user: ""))
        server.start()
        try await wait { server.api != nil }
        return server
    }

    // MARK: Answers

    @Test func whatIsAdult() {
        // Real data: Kagane, "One Piece CG Shuu NamiRobi (Doujinshi) (CG)".
        let genres = ["Manga", "Full Color", "Oneshot", "Doujinshi"]
        let table = "| Namespace | Tags |\n| :- | :- |\n| parody | one piece |\n| female | bikini |\n| mixed | group |\n| other | cg, mosaic censorship |"
        #expect(Adult.isAdult(genres, table, sourceIsAdult: true) && Adult.isAdult([], table, sourceIsAdult: false))
        #expect(Adult.isAdult(genres, "", sourceIsAdult: true) && !Adult.isAdult(genres, "", sourceIsAdult: false))
        // Real data: a free manga in an 18+ source.
        #expect(!Adult.isAdult(["Ação", "Aventura", "Sci-Fi"], "Quando criança, Luffy foi inspirado a se tornar um pirata...", sourceIsAdult: true))
        #expect(Adult.hasAdultGenre(["Action", "Hentai"]) && Adult.hasAdultGenre([" ADULT "]))
        #expect(!Adult.hasAdultGenre(["Ecchi", "Romance"]) && !Adult.hasAdultGenre([]))
    }

    @Test func infoNeedsTheResultOfTheFetch() async throws {
        let server = try await FakeServer()
        for (answer, isValid) in [(#"{"data":{}}"#, false), (#"{"data":{"fetchMangaAndChapters":null}}"#, false),
                                  (#"{"data":{"fetchMangaAndChapters":[]}}"#, false), (#"{"data":{"fetchMangaAndChapters":true}}"#, false),
                                  (#"{"data":{"fetchMangaAndChapters":{"clientMutationId":null}}}"#, true)] {
            server.respond = {
                $0.contains("fetchMangaAndChapters") ? answer
                    : #"{"data":{"manga":{"genre":[],"description":null,"initialized":false,"source":{"isNsfw":false}},"chapters":{"nodes":[]}}}"#
            }
            let info = try? await server.api.info(ofManga: 1)
            #expect((info != nil) == isValid, "\(answer)")
        }
    }

    /// What the server has is not asked to the source again.
    @Test func infoAsksOnlyForWhatIsMissing() async throws {
        let server = try await answering("""
            {"data":{"manga":{"genre":["Action"],"description":null,"initialized":false,"source":null},
             "chapters":{"nodes":[{"uploadDate":"0"},{"uploadDate":"2000"},{"uploadDate":"1000"}]}}}
            """)
        var requests = 0
        server.respond = { _ in requests += 1; return nil }
        #expect(try await server.api.info(ofManga: 1) == MangaInfo(chapterCount: 3, firstUpload: 1000, lastUpload: 2000, isAdult: false))
        #expect(requests == 1)
    }

    @Test func aStuckSourceDoesNotHoldTheOthers() async throws {
        let server = try await FakeServer()
        server.hold("manga(id", chapter: 1)
        let start = ContinuousClock.now
        await #expect(throws: (any Error).self) { try await server.api.info(ofManga: 1, within: 0.3) }
        #expect(ContinuousClock.now - start < .seconds(2))
        server.letGo()
    }

    @Test func mutationsNeedTheirResult() async throws {
        for (name, change) in [("trackProgress", { try await $0.trackProgress(1) }), ("setSettings", { try await $0.setSetting("x", 1) }),
                               ("enqueueChapterDownloads", { try await $0.enqueueDownloads([1]) })] as [(String, (API) async throws -> Void)] {
            for answer in [#"{"data":{}}"#, #"{"data":{"\#(name)":null}}"#, #"{"data":{"\#(name)":true}}"#] {
                let server = try await answering(answer)
                server.respond = { _ in answer }
                await #expect(throws: (any Error).self, "\(answer)") { try await change(server.api) }
            }
        }
    }

    @Test func anUpdateIsRunningOnlyWhenTheServerSaysSo() async throws {
        for (status, isRunning) in [(#"{"jobsInfo":{"isRunning":true}}"#, true), (#"{"jobsInfo":{"isRunning":false}}"#, false), (#"{"jobsInfo":{}}"#, false), ("null", false)] {
            let server = try await answering(#"{"data":{"updateLibrary":{"updateStatus":\#(status)}}}"#)
            #expect(try await server.api.updateLibrary() == isRunning, "\(status)")
        }
        let server = try await answering(#"{"data":{"updateLibrary":null}}"#)
        await #expect(throws: (any Error).self) { try await server.api.updateLibrary() }
    }

    /// The first chapters of a manga came with it, and are not news.
    @Test func updatesAreWhatCameAfterTheManga() async throws {
        let server = try await FakeServer()
        func chapter(_ id: Int, manga: Int, fetched: Int, added: Int) -> String {
            #"{"id":\#(id),"name":"c","sourceOrder":1,"uploadDate":"0","scanlator":null,"isRead":false,"isBookmarked":false,"isDownloaded":false,"lastPageRead":0,"#
                + #""fetchedAt":"\#(fetched)","manga":{"id":\#(manga),"title":"m","thumbnailUrl":null,"inLibraryAt":"\#(added)"}}"#
        }
        let nodes = [chapter(1, manga: 1, fetched: 9000, added: 1000), chapter(2, manga: 1, fetched: 1200, added: 1000),
                     chapter(3, manga: 2, fetched: 5000, added: 1000), chapter(4, manga: 2, fetched: 8000, added: 1000)]
        server.respond = {
            $0.contains("inLibrary") ? #"{"data":{"chapters":{"nodes":[\#(nodes.joined(separator: ","))]}}}"#
                : #"{"data":{"m1":{"nodes":[{"fetchedAt":"1200"}]},"m2":{"nodes":[{"fetchedAt":"5000"}]}}}"#
        }
        #expect(try await server.api.updates().map(\.id) == [1, 4])
    }

    // MARK: Lists

    @Test func repeatedPagesDoNotEndOrLoopTheList() throws {
        var results = SourceModel.Results()
        func add(_ ids: [Int], hasNext: Bool = true) throws -> [Int] { results.add(try mangas(ids), hasNext: hasNext).map(\.id) }
        #expect(try add([1, 2, 3]) == [1, 2, 3] && results.hasMore)
        #expect(try add([3, 4]) == [4] && results.hasMore)
        #expect(try add([1, 2]) == [] && results.hasMore)
        #expect(try add([1, 2]) == [] && results.hasMore)
        // Something new counts from the beginning.
        #expect(try add([2, 5]) == [5] && results.hasMore)
        for repeats in 1...SourceModel.maxRepeats {
            #expect(try add([5]) == [] && results.hasMore == (repeats < SourceModel.maxRepeats))
        }
        #expect(try add([6], hasNext: false) == [6] && !results.hasMore)
    }

    @Test func resultsAreSortedWithUnknownLast() throws {
        // Real counts of a search; 99 did not answer.
        let counts = [35: 711, 334: 5, 297: 33, 37: 136]
        let sorted = SearchModel.sorted(try mangas([99, 35, 334, 297, 37]), .chapters) {
            counts[$0.id].map { MangaInfo(chapterCount: $0, isAdult: false) }
        }
        #expect(sorted.map(\.id) == [35, 37, 297, 334, 99])
        // Of the same year, in the order of the source.
        let dates = [1: 1_425_168_000_000, 2: 1_700_000_000_000, 3: 1_690_000_000_000]
        #expect(SearchModel.sorted(try mangas([1, 3, 2]), .year) { MangaInfo(chapterCount: 1, firstUpload: dates[$0.id], isAdult: false) }.map(\.id) == [3, 2, 1])
    }

    @Test func hiddenAdultSourcesAreNotAsked() {
        // 3 came from both.
        let common = (isAdult: false, mangas: [1, 2, 3]), adult = (isAdult: true, mangas: [3, 4, 5])
        #expect(SearchModel.askable([common, adult], showsAdult: true) == [1, 2, 3, 4, 5])
        #expect(SearchModel.askable([common, adult], showsAdult: false) == [1, 2, 3])
        #expect(SearchModel.askable([adult], showsAdult: false).isEmpty)
    }

    /// A search with a normal source, one that fails and one 18+, held back until it is shown.
    @Test func theSearchHoldsBackWhatIsAdult() async throws {
        let fake = try await FakeServer(), server = try await connected(fake)
        var searched: [String] = []
        fake.respond = { request in
            if request.contains("fetchSourceManga") {
                let source = ["10", "20", "30"].first { request.contains(#""source":"\#($0)""#) }!
                searched.append(source)
                if source == "20" { return #"{"errors":[{"message":"no luck"}]}"# }
                let id = Int(source)!
                return #"{"data":{"fetchSourceManga":{"hasNextPage":false,"mangas":[{"id":\#(id + 1),"title":"a"},{"id":\#(id + 2),"title":"b"}]}}}"#
            }
            // The second one is 18+.
            return """
                {"data":{"manga":{"genre":["\(request.contains(#""id":12"#) ? "Hentai" : "Action")"],"description":"","initialized":true,"source":null},
                 "chapters":{"nodes":[{"uploadDate":"5"}]}}}
                """
        }
        let sources = try JSONDecoder().decode([Source].self, from: Data("""
            [{"id":"10","lang":"en","displayName":"Ten","iconUrl":null,"isNsfw":false,"supportsLatest":true},
             {"id":"20","lang":"en","displayName":"Twenty","iconUrl":null,"isNsfw":false,"supportsLatest":true},
             {"id":"30","lang":"en","displayName":"Thirty","iconUrl":null,"isNsfw":true,"supportsLatest":true}]
            """.utf8))
        let search = SearchModel("x", in: sources, showsAdult: false, server: server)
        #expect(search.total == 2)
        search.appear()
        try await wait { !search.isSearching && !search.isAsking && search.groups.count == 1 && search.shown(search.groups[0]).waiting == 0 }
        #expect(Set(searched) == ["10", "20"])
        #expect(search.failures.map(\.reason) == ["no luck"] && search.failures.map(\.sources) == [["Twenty"]])
        let shown = search.shown(search.groups[0])
        #expect(shown.mangas.map(\.id) == [11] && shown.adult == 1)

        search.showsAdult = true
        try await wait { !search.isSearching }
        #expect(searched.suffix(1) == ["30"] && search.total == 3 && search.groups.count == 2)
        #expect(search.groups.map { search.shown($0).mangas.count } == [2, 2])
    }

    // MARK: Updates

    /// What happens at each question, in order; when they are over, none is running.
    private enum Check {
        case says(Bool), fails
        /// A request is accepted while this question is on its way, which then ends as the next one.
        case asked(Bool)
        /// The same, in the pause before it.
        case askedInPause(Bool)
    }

    private struct Followed: Equatable {
        var outcome: UpdateFollow.Outcome
        var reloads: Bool
        /// Questions since the last request.
        var questions: Int
    }

    private func follow(_ checks: [Check], end: UpdateJobs = .init(isRunning: false, finishedJobs: 4, totalJobs: 4, skippedMangasCount: 0)) async -> Followed {
        let follow = UpdateFollow()
        var checks = checks, since = 0
        func accept(_ isRunning: Bool) { (follow.requested, since) = (isRunning, 0) }
        let (outcome, reloads) = await follow.run {
            since += 1
            if case .asked(let isRunning) = checks.first {
                accept(isRunning)
                checks.removeFirst()
            }
            var jobs = end
            switch checks.isEmpty ? .says(false) : checks.removeFirst() {
            case .says(let isRunning): jobs.isRunning = isRunning
            default: throw Down()
            }
            return jobs
        } pause: {
            if case .askedInPause(let isRunning) = checks.first {
                accept(isRunning)
                checks.removeFirst()
            }
        } show: { _ in }
        return Followed(outcome: outcome, reloads: reloads, questions: since)
    }

    /// A question made before the request says nothing about it.
    @Test func aQuestionFromBeforeTheRequestDoesNotEndIt() async {
        for said in [true, false] {
            for before in [[Check.asked(said), .says(false)], [.fails, .fails, .fails, .fails, .asked(said), .fails]] {
                #expect(await follow(before + [.says(true), .says(false)]) == Followed(outcome: .done, reloads: true, questions: 2))
            }
        }
        #expect(await follow([.asked(true), .fails]) == Followed(outcome: .done, reloads: true, questions: 1))
        #expect(await follow([.asked(false), .fails]) == Followed(outcome: .unconfirmed, reloads: true, questions: 4))
    }

    @Test func aRequestHasItsOwnCountOfFailures() async {
        func fails(_ count: Int) -> [Check] { Array(repeating: .fails, count: count) }
        #expect(await follow(fails(4) + [.askedInPause(true)] + fails(4) + [.says(true), .says(false)]) == Followed(outcome: .done, reloads: true, questions: 6))
        for asked in [Check.askedInPause(true), .askedInPause(false), .asked(true)] {
            #expect(await follow(fails(4) + [asked] + fails(9)) == Followed(outcome: .lost("down"), reloads: true, questions: 5))
        }
        #expect(await follow(fails(9)) == Followed(outcome: .idle, reloads: false, questions: 5))
    }

    @Test func howAnUpdateEnded() async {
        func jobs(_ finished: Int, _ total: Int, _ skipped: Int) -> UpdateJobs { .init(isRunning: false, finishedJobs: finished, totalJobs: total, skippedMangasCount: skipped) }
        #expect(await follow([.says(true)], end: jobs(5, 5, 2)).outcome == .skipped(2))
        #expect(await follow([.says(true)], end: jobs(2, 5, 0)).outcome == .stopped(2, of: 5))
        #expect(await follow([], end: jobs(0, 0, 0)) == Followed(outcome: .idle, reloads: false, questions: 1))
        // Over before the first question, with some left out.
        #expect(await follow([.asked(false)], end: jobs(0, 0, 3)) == Followed(outcome: .skipped(3), reloads: true, questions: 4))
    }

    // MARK: Settings

    private static let settings = """
        {"data":{"settings":{"excludeUnreadChapters":false,"excludeNotStarted":false,"excludeCompleted":false,"globalUpdateInterval":0,
         "updateMangas":%A,"autoDownloadNewChapters":false,"downloadAsCbz":%B},"aboutServer":{"version":"v1"}}}
        """
    private static let saved = #"{"data":{"setSettings":{"clientMutationId":null}}}"#

    /// One change goes at a time, and the last value chosen goes last.
    @Test func theLastValueChosenIsSentLast() async throws {
        let fake = try await FakeServer(), server = try await connected(fake), model = ServerSettingsModel(server: server)
        var sent: [String] = [], loads = 0
        fake.respond = { request in
            guard request.contains("setSettings") else {
                loads += 1
                return Self.settings.replacing("%A", with: "false").replacing("%B", with: "false")
            }
            sent.append(["updateMangas\":true", "downloadAsCbz\":true", "downloadAsCbz\":false"].first(where: request.contains) ?? "?")
            if sent.count == 1 {
                model.set(\.updateMangas, "updateMangas", true)
                model.set(\.downloadAsCbz, "downloadAsCbz", false)
                model.set(\.downloadAsCbz, "downloadAsCbz", true)
            }
            return Self.saved
        }
        await model.load()
        model.set(\.downloadAsCbz, "downloadAsCbz", true)
        try await wait { sent.count == 3 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(sent == ["downloadAsCbz\":true", "updateMangas\":true", "downloadAsCbz\":true"])
        #expect(loads == 1 && model.values?.downloadAsCbz == true && model.values?.updateMangas == true)
    }

    /// One is refused, and the other changes while they load again: that load is dropped, and another one shows
    /// the first as the server has it, and keeps the second.
    @Test func aChangeDoesNotCancelTheRecoveryOfAnother() async throws {
        let fake = try await FakeServer(), server = try await connected(fake), model = ServerSettingsModel(server: server)
        var loads = 0, cbz = false
        fake.respond = { request in
            if request.contains("updateMangas\":true") { return #"{"errors":[{"message":"refused"}]}"# }
            if request.contains("downloadAsCbz\":true") {
                cbz = true
                return Self.saved
            }
            loads += 1
            let answer = Self.settings.replacing("%A", with: "false").replacing("%B", with: "\(cbz)")
            if loads == 2 { model.set(\.downloadAsCbz, "downloadAsCbz", true) }
            return answer
        }
        await model.load()
        model.set(\.updateMangas, "updateMangas", true)
        try await wait { loads == 3 && model.values?.updateMangas == false }
        #expect(model.values?.downloadAsCbz == true && cbz)
    }

    // MARK: Backup

    @Test func aRestoreWithoutAnAnswerMayHaveStarted() async throws {
        let accepting = try await answering(#"{"data":{"restoreBackup":{"id":"7"}}}"#)
        #expect(try await accepting.api.restoreBackup("b", Data("x".utf8)) == "7")
        for body in [#"{"errors":[{"message":"bad backup"}]}"#, #"{"data":null,"errors":[{"message":"bad backup"}]}"#,
                     #"{"data":{"restoreBackup":null},"errors":[{"message":"bad backup"}]}"#] {
            let server = try await answering(body)
            await #expect(throws: RestoreError.refused("bad backup"), "\(body)") { try await server.api.restoreBackup("b", Data()) }
        }
        for body in [#"{"data":{}}"#, #"{"data":{"restoreBackup":null}}"#, "not json", #"{"errors":[null]}"#, #"{"errors":[{}]}"#, #"{"errors":{"message":"x"}}"#,
                     #"{"errors":[{"message":"bad backup"},null]}"#, #"{"errors":[{"message":7}]}"#, #"{"errors":[{"message":null}]}"#, #"{"errors":[{"message":" "}]}"#,
                     // A restore and errors.
                     #"{"data":{"restoreBackup":{"id":"7"}},"errors":[{"message":"x"}]}"#] {
            let server = try await answering(body)
            do {
                _ = try await server.api.restoreBackup("b", Data())
                Issue.record("\(body)")
            } catch { if case .refused = error { Issue.record("\(body)") } }
        }
    }

    @Test func aRestoreStatusNeedsTheField() async throws {
        let server = try await answering(#"{"data":{}}"#)
        await #expect(throws: APIError.self) { try await server.api.restoreStatus("1") }
        server.answers = [#"{"data":{"restoreStatus":null}}"#]
        #expect(try await server.api.restoreStatus("1") == nil)
        server.answers = [#"{"data":{"restoreStatus":{"state":"RESTORING_MANGA","totalManga":4,"mangaProgress":1}}}"#]
        #expect(try await server.api.restoreStatus("1") == RestoreStatus(state: "RESTORING_MANGA", totalManga: 4, mangaProgress: 1))
    }

    /// A restore whose end was not seen is asked about before another one starts, until its end is known.
    @Test func anUnconfirmedRestoreIsAskedAboutFirst() async throws {
        let fake = try await FakeServer(), server = try await connected(fake)
        let file = FileManager.default.temporaryDirectory.appending(component: "\(UUID().uuidString).tachibk")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var restore = "", status = "", restored = 0
        fake.respond = {
            $0.contains("validateBackup") ? #"{"data":{"validateBackup":{"missingSources":[{"name":"A"}],"missingTrackers":[]}}}"#
                : $0.contains("restoreBackup") ? restore : status
        }
        let model = BackupModel(server: server, notices: Notices(), interval: .milliseconds(1)) { restored += 1 }
        model.choose = { file }
        func ready() throws -> BackupModel.Backup {
            guard case .ready(let backup) = model.state else { throw Down() }
            return backup
        }

        // Sent without an answer: nothing to ask about, so the person decides.
        await model.start()
        #expect(try ready().missingSources == ["A"])
        restore = "not json"
        await model.restore(try ready())
        #expect(model.unconfirmed == .sent)
        await model.start()
        guard case .unsure = model.state else { throw Down() }
        // Gone on over it and given up, or refused: still to be asked about.
        model.choose = { nil }
        await model.startAnyway()
        #expect(model.unconfirmed == .sent && !model.isBusy)
        model.choose = { file }
        await model.startAnyway()
        restore = #"{"errors":[{"message":"bad"}]}"#
        await model.restore(try ready())
        #expect(model.unconfirmed == .sent)

        // Started, and the server stops answering.
        await model.startAnyway()
        (restore, status) = (#"{"data":{"restoreBackup":{"id":"7"}}}"#, "not json")
        await model.restore(try ready())
        #expect(model.unconfirmed == .started("7") && restored == 0)
        await model.start()
        guard case .unsure = model.state else { throw Down() }
        model.cancel()

        // It ended meanwhile: another one can start, and this one is seen to the end.
        status = #"{"data":{"restoreStatus":{"state":"SUCCESS","totalManga":2,"mangaProgress":2}}}"#
        await model.start()
        #expect(model.unconfirmed == nil)
        await model.restore(try ready())
        #expect(model.unconfirmed == nil && restored == 1 && !model.isBusy)
    }

    // MARK: Trackers

    /// Only the browser sent by this attempt completes it.
    @Test func theLoginTakesItsOwnAnswerOnly() async throws {
        let callback = try await LoginCallback(), other = try await LoginCallback()
        #expect(callback.path != other.path)
        #expect(callback.isAnswer(callback.path) && callback.isAnswer(callback.path + "?code=1"))
        for target in ["/callback?code=1", callback.path + "0", "/favicon.ico", other.path] { #expect(!callback.isAnswer(target)) }

        let page = try #require(callback.page("https://service.test/login?client=1"))
        let state = try #require(URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems?.last { $0.name == "state" }?.value)
        let address = try #require(try JSONDecoder().decode([String: String].self, from: Data(state.utf8))["redirectUrl"])
        #expect(callback.page("http://service.test/login?client=1") == nil)
        let base = address.dropLast(callback.path.count)
        for (target, status) in [("/favicon.ico", 404), (callback.path + "?code=a%20b", 200)] {
            let (_, response) = try await URLSession.shared.data(from: try #require(URL(string: base + target)))
            #expect((response as? HTTPURLResponse)?.statusCode == status)
        }
        #expect(try await callback.wait() == address + "?code=a%20b")
    }

    @Test func theLoginCanBeCancelled() async throws {
        let callback = try await LoginCallback()
        let waiting = Task { try await callback.wait() }
        try await Task.sleep(for: .milliseconds(20))
        waiting.cancel()
        #expect(try await waiting.value == nil)
        await #expect(throws: (any Error).self) { try await LoginCallback().wait(.milliseconds(10)) }
    }
}
