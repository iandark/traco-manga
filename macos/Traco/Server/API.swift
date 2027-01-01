import Foundation

/// Why the server did not do what was asked, ready to be shown.
struct APIError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    static func invalid(_ detail: String) -> APIError {
        APIError(message: String(localized: "The server sent an invalid response: \(detail)"))
    }
}

/// Client of Suwayomi-Server: GraphQL, and the images by HTTP. The rules are those of linux/src/api.rs.
struct API: Sendable {
    let base: String
    private let authorization: String?

    /// Without cache or cookies on the disk. Pages have a limit of their own (see `Turnstile`).
    static let session = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: configuration, delegate: SameServer(), delegateQueue: nil)
    }()

    init(base: String, user: String, password: String) {
        self.base = base.hasSuffix("/") ? String(base.dropLast()) : base
        authorization = user.isEmpty ? nil : "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
    }

    // MARK: Requests

    func request(_ path: String, timeout: TimeInterval) throws -> URLRequest {
        // The server gives covers without its address; the password goes to no other one.
        let isOther = path.hasPrefix("http://") || path.hasPrefix("https://")
        guard let url = URL(string: isOther ? path : base + path) else { throw APIError.invalid(path) }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        if !isOther { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        return request
    }

    func query<T: Decodable>(_ query: String, _ variables: [String: Any] = [:], timeout: TimeInterval = 90) async throws -> T {
        var request = try request("/api/graphql", timeout: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        return try Self.data(of: try await send(request))
    }

    func send(_ request: URLRequest, over session: URLSession = session) async throws -> Data {
        let (data, response) = try await session.data(for: request)
        try Self.check(response)
        return data
    }

    /// The `data` of a GraphQL response, or the error it reports. A response that is not one, or that
    /// has no data, is an error, never an empty success.
    static func data<T: Decodable>(of response: Data) throws -> T {
        do {
            // Errors first: with them, the data may not have the expected form.
            if let failure = try JSONDecoder().decode(Failures.self, from: response).errors?.first {
                throw APIError(message: ServerMessage.describe(failure.message ?? String(localized: "unknown error")))
            }
            if let data = try JSONDecoder().decode(Envelope<T>.self, from: response).data { return data }
        } catch let error as DecodingError {
            throw APIError.invalid(error.summary)
        }
        throw APIError(message: String(localized: "The server sent an invalid response"))
    }

    /// Runs the mutation `name` and returns its result, which must be there: GraphQL lets it be null,
    /// and that does not confirm the change.
    func mutate<T: Decodable>(_ name: String, _ query: String, _ variables: [String: Any] = [:], timeout: TimeInterval = 90) async throws -> T {
        let data: [String: T?] = try await self.query(query, variables, timeout: timeout)
        guard let result = data[name] ?? nil else { throw APIError.invalid("no \(name)") }
        return result
    }

    func run(_ name: String, _ query: String, _ variables: [String: Any] = [:], timeout: TimeInterval = 90) async throws {
        let _: Done = try await mutate(name, query, variables, timeout: timeout)
    }

    /// A page or a cover, in a file that no longer has a name: it goes away when it is closed.
    /// One larger than `limit` is stopped on the way.
    func file(_ path: String, limit: Int64 = 64 << 20) async throws -> FileHandle {
        // Slower than this, it is a source that is stuck.
        let request = try request(path, timeout: 25), watcher = DownloadWatcher(limit: limit)
        let url: URL, response: URLResponse
        do { (url, response) = try await Self.session.download(for: request, delegate: watcher) } catch {
            throw watcher.isTooLarge ? DecoderError.tooBig : error
        }
        defer { try? FileManager.default.removeItem(at: url) }
        try Self.check(response)
        let file = try FileHandle(forReadingFrom: url)
        if try file.seekToEnd() > limit { throw DecoderError.tooBig }
        return file
    }

    static func check(_ response: URLResponse) throws {
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw APIError.invalid("no HTTP") }
        if !(200..<300).contains(status) { throw APIError.invalid("HTTP \(status)") }
    }

    // MARK: Queries

    /// Whether a Suwayomi server answers, one that says its version, with this user and password.
    func ping() async -> Bool {
        struct Answer: Decodable {
            struct About: Decodable { let version: String }
            let aboutServer: About
        }
        let answer: Answer? = try? await query("{ aboutServer { version } }", timeout: 5)
        return answer != nil
    }

    func library() async throws -> Library {
        struct Answer: Decodable {
            let categories: Nodes<Category>
            let mangas: Nodes<LibraryManga>
        }
        let answer: Answer = try await query("""
            {
                categories { nodes { id name order default } }
                mangas(condition: { inLibrary: true }) {
                    nodes { id title thumbnailUrl unreadCount downloadCount categories { nodes { id } } source { displayName } }
                }
            }
            """)
        return Library(categories: answer.categories.nodes.filter { !$0.default }.sorted { $0.order < $1.order },
                       mangas: answer.mangas.nodes.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending })
    }

    /// Details, and the chapters from the oldest to the newest. With `refreshing`, the server asks
    /// the source first.
    func manga(_ id: Int, refreshing: Bool = false) async throws -> (Manga, [Chapter]) {
        if refreshing {
            try await run("fetchMangaAndChapters", """
                mutation($id: Int!) {
                    fetchMangaAndChapters(input: { id: $id, fetchManga: true, fetchChapters: true }) { clientMutationId }
                }
                """, ["id": id])
        }
        struct Answer: Decodable {
            let manga: Manga
            let chapters: Nodes<Chapter>
        }
        let answer: Answer = try await query("""
            query($id: Int!) {
                manga(id: $id) {
                    id title author artist description genre status realUrl inLibrary thumbnailUrl source { displayName }
                }
                chapters(condition: { mangaId: $id }, orderBy: SOURCE_ORDER, orderByType: ASC) { nodes { \(Chapter.fields) } }
            }
            """, ["id": id])
        return (answer.manga, answer.chapters.nodes)
    }

    /// The last chapter opened of each manga, from the newest, without what `isVisible` hides. Reads
    /// on until there are `limit`, so that hidden ones do not take the place of the others.
    func history(limit: Int = 150, isVisible: @Sendable (HistoryEntry) -> Bool) async throws -> [HistoryEntry] {
        struct Answer: Decodable { let chapters: Nodes<HistoryEntry> }
        let count = 500
        var seen = Set<Int>(), entries: [HistoryEntry] = []
        for part in 0..<20 {
            let answer: Answer = try await query("""
                query($first: Int!, $offset: Int!) {
                    chapters(filter: { lastReadAt: { greaterThan: "0" } }, orderBy: LAST_READ_AT, orderByType: DESC,
                             first: $first, offset: $offset) {
                        nodes { \(Chapter.fields) lastReadAt manga { id title thumbnailUrl } }
                    }
                }
                """, ["first": count, "offset": part * count])
            entries += answer.chapters.nodes.filter { seen.insert($0.manga.id).inserted && isVisible($0) }
            if answer.chapters.nodes.count < count || entries.count >= limit { break }
        }
        return Array(entries.prefix(limit))
    }

    /// The addresses of the pages, which the server asks the source for if needed, and where the
    /// chapter is now, if the server says.
    func pages(_ chapter: Int) async throws -> ([String], ReadingPosition?) {
        struct Pages: Decodable {
            let pages: [String]
            let chapter: ReadingPosition?
        }
        let answer: Pages = try await mutate("fetchChapterPages", """
            mutation($id: Int!) {
                fetchChapterPages(input: { chapterId: $id }) { pages chapter { lastPageRead isRead } }
            }
            """, ["id": chapter])
        return (answer.pages, answer.chapter)
    }

    // MARK: Changes

    /// Done only once the server answers with the chapter as it now is, and that is what was asked.
    func setProgress(_ chapter: Int, _ position: ReadingPosition) async throws {
        struct Answer: Decodable { let chapter: SavedChapter }
        let answer: Answer = try await mutate("updateChapter", """
            mutation($id: Int!, $page: Int!, $read: Boolean!) {
                updateChapter(input: { id: $id, patch: { lastPageRead: $page, isRead: $read } }) {
                    chapter { id isRead lastPageRead pageCount }
                }
            }
            """, ["id": chapter, "page": position.page, "read": position.isRead])
        try answer.chapter.check(chapter, position)
    }

    /// Marks chapters as read or not, from their first page. Done only once the server answers with
    /// every one of them in that state.
    func setRead(_ chapters: [Int], _ isRead: Bool) async throws {
        struct Answer: Decodable { let chapters: [SavedChapter] }
        let answer: Answer = try await mutate("updateChapters", """
            mutation($ids: [Int!]!, $read: Boolean!) {
                updateChapters(input: { ids: $ids, patch: { isRead: $read, lastPageRead: 0 } }) {
                    chapters { id isRead lastPageRead pageCount }
                }
            }
            """, ["ids": chapters, "read": isRead])
        for id in chapters {
            guard let saved = answer.chapters.first(where: { $0.id == id }) else { throw SavedChapter.notSaved(id) }
            try saved.check(id, ReadingPosition(page: 0, isRead: isRead))
        }
    }

    func setInLibrary(_ manga: Int, _ inLibrary: Bool) async throws {
        try await run("updateManga", """
            mutation($id: Int!, $v: Boolean!) {
                updateManga(input: { id: $id, patch: { inLibrary: $v } }) { clientMutationId }
            }
            """, ["id": manga, "v": inLibrary])
    }

    // MARK: Categories

    func categories() async throws -> [Category] {
        struct Answer: Decodable { let categories: Nodes<Category> }
        let answer: Answer = try await query("{ categories { nodes { id name order default } } }")
        return answer.categories.nodes.filter { !$0.default }.sorted { $0.order < $1.order }
    }

    func createCategory(_ name: String) async throws {
        try await run("createCategory",
                      "mutation($name: String!) { createCategory(input: { name: $name }) { clientMutationId } }", ["name": name])
    }

    func renameCategory(_ id: Int, _ name: String) async throws {
        try await run("updateCategory", """
            mutation($id: Int!, $name: String!) { updateCategory(input: { id: $id, patch: { name: $name } }) { clientMutationId } }
            """, ["id": id, "name": name])
    }

    func deleteCategory(_ id: Int) async throws {
        try await run("deleteCategory",
                      "mutation($id: Int!) { deleteCategory(input: { categoryId: $id }) { clientMutationId } }", ["id": id])
    }

    /// `position` starts at 1.
    func moveCategory(_ id: Int, to position: Int) async throws {
        try await run("updateCategoryOrder", """
            mutation($id: Int!, $pos: Int!) { updateCategoryOrder(input: { id: $id, position: $pos }) { clientMutationId } }
            """, ["id": id, "pos": position])
    }

    func categories(ofManga id: Int) async throws -> Set<Int> {
        struct Answer: Decodable {
            struct Manga: Decodable { let categories: Nodes<Category> }
            let manga: Manga
        }
        let answer: Answer = try await query(
            "query($id: Int!) { manga(id: $id) { categories { nodes { id name order default } } } }", ["id": id])
        return Set(answer.manga.categories.nodes.filter { !$0.default }.map(\.id))
    }

    func setCategories(ofManga id: Int, adding: Set<Int>, removing: Set<Int>) async throws {
        try await run("updateMangaCategories", """
            mutation($id: Int!, $add: [Int!], $remove: [Int!]) {
                updateMangaCategories(input: { id: $id, patch: { addToCategories: $add, removeFromCategories: $remove } }) {
                    clientMutationId
                }
            }
            """, ["id": id, "add": Array(adding), "remove": Array(removing)])
    }
}

private struct Failures: Decodable {
    struct Failure: Decodable { let message: String? }
    let errors: [Failure]?
}

private struct Envelope<T: Decodable>: Decodable { let data: T? }

/// A redirect goes only to the same server: anywhere else, it would take the password along.
final class SameServer: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        let from = response.url, to = request.url
        return from?.scheme == to?.scheme && from?.host() == to?.host() && from?.port == to?.port ? request : nil
    }
}

private extension DecodingError {
    /// What is wrong, without the whole description.
    var summary: String {
        switch self {
        case .keyNotFound(let key, _): "no \(key.stringValue)"
        case .typeMismatch(_, let context), .valueNotFound(_, let context):
            context.codingPath.isEmpty ? "no object" : context.codingPath.map(\.stringValue).joined(separator: ".")
        default: "no JSON"
        }
    }
}
