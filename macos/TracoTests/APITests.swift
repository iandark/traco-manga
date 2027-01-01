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
        // Of this run only: one that was interrupted does not change the next.
        let url = "https://\(UUID().uuidString.lowercased()).invalid", address = try ServerAddress(typed: url, user: "me")
        do {
            #expect(try await address.password() == "")
            try await address.setPassword("first")
            try await address.setPassword("sécret")
            #expect(try await address.password() == "sécret")
            #expect(try await ServerAddress(typed: url, user: "you").password() == "")
            try await address.deletePassword()
            #expect(try await address.password() == "")
            // Nothing to delete is not a failure.
            try await address.deletePassword()
        } catch {
            try? await address.deletePassword()
            throw error
        }
    }

    private static let inUse = try! ServerAddress(typed: "https://a.invalid", user: "me")

    private func form(saved: String? = "secret") -> ServerForm {
        var form = ServerForm(Self.inUse)
        if let saved { form.show(saved: saved, askedBy: form.id) }
        return form
    }

    @Test func thePasswordDoesNotFollowToAnotherServer() {
        #expect(form().password == "secret" && !form().isChanged)
        for change in [{ $0.url = "https://b.invalid" }, { $0.user = "you" }, { $0.url = "" }] as [(inout ServerForm) -> Void] {
            // The one saved, and one typed in its place.
            for typed in [nil, "new"] {
                var form = form()
                if let typed { form.password = typed }
                change(&form)
                #expect(form.password == "" && form.isChanged)
                (form.url, form.user) = (Self.inUse.url, Self.inUse.user)
                #expect(form.password == "secret" && !form.isChanged, "back to the one in use")
            }
        }
        // Typed for another one, and then for a third.
        for change in [{ $0.url = "https://c.invalid" }, { $0.user = "you" }] as [(inout ServerForm) -> Void] {
            var form = form()
            form.url = "https://b.invalid"
            form.password = "other"
            form.url = "b.invalid/"
            #expect(form.password == "other", "the same server, written in another way")
            change(&form)
            #expect(form.password == "")
        }
        var same = form()
        same.url = "a.invalid/"
        #expect(same.password == "secret" && !same.isChanged)
    }

    /// While the Keychain does not answer, or if it fails, there is no password to apply.
    @Test func aPasswordNotKnownIsNotReplaced() {
        var form = form(saved: nil)
        #expect(!form.isChanged)
        form.url = "https://a.invalid/"
        #expect(!form.isChanged, "it would save an empty one")
        form.show(saved: "secret", askedBy: form.id)
        #expect(form.password == "secret" && !form.isChanged)
        // Typed before the answer: it stays.
        var typed = self.form(saved: nil)
        typed.password = "new"
        #expect(typed.isChanged)
        typed.show(saved: "secret", askedBy: typed.id)
        #expect(typed.password == "new" && typed.isChanged)
        // The address was changed before the answer.
        var late = self.form(saved: nil)
        late.url = "https://b.invalid"
        late.show(saved: "secret", askedBy: late.id)
        #expect(late.password == "")
        // Another server is in use since it was asked.
        let old = self.form(saved: nil)
        var new = ServerForm(try? ServerAddress(typed: "https://b.invalid", user: "me"))
        new.show(saved: "secret", askedBy: old.id)
        #expect(new.password == "" && !new.isChanged)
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
