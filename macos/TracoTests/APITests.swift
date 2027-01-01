import Foundation
import Testing
@testable import Traco

/// The cases of linux/src/api.rs and of linux/src/server.rs.
@MainActor struct APITests {
    private func fails(_ answer: String, _ request: (API) async throws -> Void) async throws -> Bool {
        let server = try await FakeServer()
        server.answers = [answer]
        do { try await request(server.api) } catch { return true }
        return false
    }

    @Test func incompleteAnswersAreErrors() async throws {
        for answer in ["", "[1]", "\"text\"", "{}", #"{"data":null}"#, #"{"data":{}}"#, #"{"data":[]}"#, #"{"data":{"updateManga":null}}"#,
                       #"{"data":{"updateManga":[]}}"#, #"{"errors":[{"message":"x"}],"data":{"updateManga":{}}}"#, #"{"errors":[{}]}"#] {
            #expect(try await fails(answer) { try await $0.setInLibrary(1, true) }, "\(answer)")
        }
        #expect(try await !fails(#"{"data":{"updateManga":{"clientMutationId":null}},"errors":[]}"#) { try await $0.setInLibrary(1, true) })
    }

    @Test func aServerIsOneThatSaysItsVersion() async throws {
        let server = try await FakeServer()
        for answer in ["", "{}", #"{"data":{"aboutServer":{}}}"#, #"{"data":{"aboutServer":{"version":1}}}"#] {
            server.answers = [answer]
            #expect(await !server.api.ping(), "\(answer)")
        }
        server.answers = [#"{"data":{"aboutServer":{"version":"v2"}}}"#]
        #expect(await server.api.ping())
        #expect(server.authorizations == ["Basic dHJhY286c2VjcmV0"])
        #expect(await !API(base: "http://127.0.0.1:1", user: "", password: "").ping())
    }

    @Test func progressIsSavedOnlyWhenTheServerConfirmsIt() async throws {
        func fails(_ chapter: String) async throws -> Bool {
            try await self.fails(#"{"data":{"updateChapter":\#(chapter)}}"#) { try await $0.setProgress(5, .init(page: 3, isRead: false)) }
        }
        for answer in ["null", "[]", "{}", #"{"clientMutationId":null}"#, #"{"chapter":null}"#, #"{"chapter":[]}"#, #"{"chapter":{"id":5}}"#,
                       // Another chapter, another state, another page.
                       #"{"chapter":{"id":6,"isRead":false,"lastPageRead":3,"pageCount":10}}"#,
                       #"{"chapter":{"id":5,"isRead":true,"lastPageRead":3,"pageCount":10}}"#,
                       #"{"chapter":{"id":5,"isRead":false,"lastPageRead":1,"pageCount":10}}"#,
                       #"{"chapter":{"id":"5","isRead":false,"lastPageRead":3,"pageCount":10}}"#] {
            #expect(try await fails(answer), "\(answer)")
        }
        #expect(try await !fails(#"{"chapter":{"id":5,"isRead":false,"lastPageRead":3,"pageCount":10}}"#))
        // The server knows the chapter with 2 pages.
        #expect(try await !fails(#"{"chapter":{"id":5,"isRead":false,"lastPageRead":2,"pageCount":2}}"#))
    }

    @Test func readMarksCountOnlyForEveryChapterConfirmed() async throws {
        func fails(_ chapters: String) async throws -> Bool {
            try await self.fails(#"{"data":{"updateChapters":{"chapters":\#(chapters)}}}"#) { try await $0.setRead([1, 2], true) }
        }
        let one = #"{"id":1,"isRead":true,"lastPageRead":0,"pageCount":9}"#, two = #"{"id":2,"isRead":true,"lastPageRead":0,"pageCount":0}"#
        for answer in ["null", "{}", "[]", "[\(one)]", "[\(one),\(two.replacing("true", with: "false"))]"] { #expect(try await fails(answer), "\(answer)") }
        #expect(try await !fails("[\(two),\(one)]"))
    }

    private func history(_ entries: [(manga: Int, readAt: Int)]) -> String {
        let nodes = entries.enumerated().map { index, entry in
            #"{"id":\#(index),"name":"c","sourceOrder":1,"uploadDate":"0","scanlator":null,"isRead":false,"isBookmarked":false,"isDownloaded":false,"#
                + #""lastPageRead":0,"lastReadAt":"\#(entry.readAt)","manga":{"id":\#(entry.manga),"title":"m","thumbnailUrl":null}}"#
        }
        return #"{"data":{"chapters":{"nodes":[\#(nodes.joined(separator: ","))]}}}"#
    }

    /// A manga appears once, by its newest chapter, and hidden ones do not take the place of others.
    @Test func historyGoesOnPastWhatIsHidden() async throws {
        let server = try await FakeServer()
        server.answers = [history((0..<500).map { (1, 1000 - $0) }), history([(2, 400), (2, 300), (3, 200)])]
        let entries = try await server.api.history(limit: 2) { $0.manga.id != 1 }
        #expect(entries.map(\.manga.id) == [2, 3] && entries[0].readAt == 400)
    }

    @Test func historyIsHiddenUntilReadAgain() throws {
        let defaults = UserDefaults(suiteName: "history-tests")!
        defaults.removePersistentDomain(forName: "history-tests")
        let preferences = Preferences(defaults: defaults)
        struct Answer: Decodable { let chapters: Nodes<HistoryEntry> }
        let answer: Answer = try API.data(of: Data(history([(1, 100), (1, 101), (2, 100)]).utf8))
        let entries = answer.chapters.nodes
        preferences.hide(entries[0], on: "")
        #expect(entries.map(preferences.historyFilter(on: "")) == [false, true, true])
        #expect(entries.map(preferences.historyFilter(on: "https://other")) == [true, true, true])
        preferences.clearHistory(on: "")
        #expect(entries.map(preferences.historyFilter(on: "")) == [false, false, false])
    }

    @Test func errorsOfSourcesSayTheCause() {
        #expect(ServerMessage.describe("java.lang.Exception: x\n\tat a.b\nCaused by: java.net.UnknownHostException: site.org").contains("DNS"))
        #expect(ServerMessage.describe("eu.kanade.HttpException: HTTP error 503").contains("503"))
        #expect(ServerMessage.describe("eu.kanade.HttpException: HTTP error 404").contains("404"))
        #expect(ServerMessage.describe("Exception while fetching data (/x) : java.io.IOException: no luck\n\tat a.b") == "no luck")
        #expect(ServerMessage.describe(String(repeating: "a", count: 200)).count == 161)
    }

    @Test func httpOnlyInThisComputer() throws {
        for typed in ["https://example.com", "example.com", "https://example.com:4567/manga/", "http://localhost:4567", "http://127.0.0.1:4567",
                      "http://127.9.9.9", "http://[::1]:4567", "HTTP://LOCALHOST"] {
            #expect(throws: Never.self, "\(typed)") { try ServerAddress(typed: typed, user: "") }
        }
        for typed in ["", "http://example.com", "http://192.168.0.2:4567", "http://127.0.0.1.example.com", "http://localhost.example.com", "http://127.1",
                      "http://[::2]", "ftp://example.com", "https://me:secret@example.com", "http://127.0.0.1@example.com", "https://"] {
            #expect(throws: (any Error).self, "\(typed)") { try ServerAddress(typed: typed, user: "") }
        }
        #expect(try ServerAddress(typed: " example.com/ ", user: " me ").url == "https://example.com")
    }

    @Test func thePasswordStaysInTheKeychain() async throws {
        let address = try ServerAddress(typed: "https://test.invalid", user: "me")
        #expect(try await address.password() == "")
        try await address.setPassword("first")
        try await address.setPassword("sécret")
        #expect(try await address.password() == "sécret")
        #expect(try await ServerAddress(typed: "https://test.invalid", user: "you").password() == "")
        try await address.deletePassword()
        #expect(try await address.password() == "")
        // Nothing to delete is not a failure.
        try await address.deletePassword()
    }

    @Test func thePasswordDoesNotFollowToAnotherServer() throws {
        let address = try ServerAddress(typed: "https://a.invalid", user: "me")
        func form() -> ServerForm {
            var form = ServerForm(address)
            form.show(saved: "secret")
            return form
        }
        #expect(form().password == "secret" && !form().isChanged)
        for change in [{ $0.url = "https://b.invalid" }, { $0.user = "you" }, { $0.url = "" }] as [(inout ServerForm) -> Void] {
            var form = form()
            change(&form)
            #expect(form.password == "" && form.isChanged)
            (form.url, form.user) = (address.url, address.user)
            #expect(form.password == "secret" && !form.isChanged, "back to the one in use")
        }
        // The same server, written in another way.
        var same = form()
        same.url = "a.invalid/"
        #expect(same.password == "secret")
        // Typed for the new one: it stays.
        var typed = form()
        typed.url = "https://b.invalid"
        typed.password = "other"
        typed.user = "you"
        #expect(typed.password == "other")
        // The Keychain answers after the address was changed.
        var late = ServerForm(address)
        late.url = "https://b.invalid"
        late.show(saved: "secret")
        #expect(late.password == "")
    }

    // MARK: Images

    @Test func anImageTooLargeIsNotAskedForAgain() async throws {
        let server = try await FakeServer()
        var asked = 0
        server.respond = { _ in asked += 1; return String(repeating: "x", count: 1000) }
        let file = try await server.api.file("/page", limit: 1000)
        #expect(try file.seekToEnd() == 1000)
        await #expect(throws: Traco.DecoderError.tooBig) { try await Turnstile(1).file("/page", server.api, limit: 999) }
        #expect(asked == 2)
    }

    /// Also with what watches the size of the download.
    @Test func anImageIsNotTakenFromAnotherServer() async throws {
        let server = try await FakeServer(), other = try await FakeServer()
        other.file = Data("x".utf8)
        server.redirect = other.base + "/page"
        await #expect(throws: (any Error).self) { try await server.api.file("/page") }
        #expect(other.authorizations.isEmpty)
    }
}
