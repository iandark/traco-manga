import Foundation

struct Source: Decodable, Identifiable, Hashable, Sendable {
    /// The folder of the server itself.
    static let localID = "0"

    let id: String
    let lang: String
    private let displayName: String
    let iconUrl: String?
    let isNsfw: Bool
    let supportsLatest: Bool

    var isLocal: Bool { id == Self.localID }
    var name: String { isLocal ? String(localized: "Local source") : displayName }
}

/// A result of a source.
struct SourceManga: Decodable, Identifiable, Sendable {
    let id: Int
    let title: String
    private let thumbnailUrl: String?

    var cover: String { coverPath(id, thumbnailUrl) }
    var link: MangaLink { MangaLink(id: id, title: title) }
}

enum SourceList: Hashable, Sendable { case popular, latest, search(String) }

struct Extension: Decodable, Identifiable, Sendable {
    fileprivate static let fields = "pkgName name lang versionName iconUrl isInstalled hasUpdate isObsolete isNsfw"

    let pkgName: String
    let name: String
    let lang: String
    let versionName: String
    let iconUrl: String?
    let isInstalled: Bool
    let hasUpdate: Bool
    let isObsolete: Bool
    let isNsfw: Bool

    var id: String { pkgName }
}

enum ExtensionAction: String { case install, update, uninstall }

/// A repository of extensions.
struct ExtensionStore: Decodable, Identifiable, Sendable {
    let indexUrl: String
    let name: String?
    var id: String { indexUrl }
}

/// What the global search asks about each result.
struct MangaInfo: Equatable, Sendable {
    var chapterCount: Int
    /// In milliseconds since 1970; nil when the source gives no dates.
    var firstUpload: Int?
    var lastUpload: Int?
    var isAdult: Bool
}

extension API {
    func sources() async throws -> [Source] {
        struct Answer: Decodable { let sources: Nodes<Source> }
        let answer: Answer = try await query("{ sources { nodes { id lang displayName iconUrl isNsfw supportsLatest } } }")
        return answer.sources.nodes.sorted {
            $0.isLocal != $1.isLocal ? $0.isLocal : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// One page of a source, from 1, and whether there is another one.
    func browse(_ source: String, _ list: SourceList, page: Int) async throws -> ([SourceManga], Bool) {
        struct Answer: Decodable {
            let mangas: [SourceManga]
            let hasNextPage: Bool
        }
        var variables: [String: Any] = ["source": source, "page": page]
        switch list {
        case .popular: variables["type"] = "POPULAR"
        case .latest: variables["type"] = "LATEST"
        case .search(let text): (variables["type"], variables["query"]) = ("SEARCH", text)
        }
        let answer: Answer = try await mutate("fetchSourceManga", """
            mutation($source: LongString!, $type: FetchSourceMangaType!, $page: Int!, $query: String) {
                fetchSourceManga(input: { source: $source, type: $type, page: $page, query: $query }) {
                    hasNextPage mangas { id title thumbnailUrl }
                }
            }
            """, variables)
        return (answer.mangas, answer.hasNextPage)
    }

    /// Chapters, dates and genres of a manga: what the server has, and from the source, in one request,
    /// only what is missing. A manga stuck at its source must not hold the others for longer than this.
    func info(ofManga id: Int, within limit: TimeInterval = 20) async throws -> MangaInfo {
        struct Upload: Decodable { let uploadDate: String }
        struct Answer: Decodable {
            struct Source: Decodable { let isNsfw: Bool }
            struct Manga: Decodable {
                let genre: [String]
                let description: String?
                let initialized: Bool
                let source: Source?
            }
            let manga: Manga
            let chapters: Nodes<Upload>
        }
        let end = Date.now + limit
        func left() throws -> TimeInterval {
            let left = end.timeIntervalSinceNow
            if left <= 0 { throw URLError(.timedOut) }
            return left
        }
        let text = """
            query($id: Int!) {
                manga(id: $id) { genre description initialized source { isNsfw } }
                chapters(condition: { mangaId: $id }) { nodes { uploadDate } }
            }
            """
        var answer: Answer = try await query(text, ["id": id], timeout: left())
        // Some sources without genres give one, empty.
        let hasGenres = answer.manga.genre.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let needsManga = !answer.manga.initialized && !hasGenres, needsChapters = answer.chapters.nodes.isEmpty
        if needsManga || needsChapters {
            try await run("fetchMangaAndChapters", """
                mutation($id: Int!, $m: Boolean!, $c: Boolean!) {
                    fetchMangaAndChapters(input: { id: $id, fetchManga: $m, fetchChapters: $c }) { clientMutationId }
                }
                """, ["id": id, "m": needsManga, "c": needsChapters], timeout: left())
            answer = try await query(text, ["id": id], timeout: left())
        }
        let dates = answer.chapters.nodes.compactMap { Int($0.uploadDate) }.filter { $0 > 0 }
        return MangaInfo(chapterCount: answer.chapters.nodes.count, firstUpload: dates.min(), lastUpload: dates.max(),
                         isAdult: Adult.isAdult(answer.manga.genre, answer.manga.description ?? "", sourceIsAdult: answer.manga.source?.isNsfw ?? false))
    }

    // MARK: Extensions

    /// The ones that the server knows. With `refreshing`, it reads its repositories first.
    func extensions(refreshing: Bool = false) async throws -> [Extension] {
        struct Fetched: Decodable { let extensions: [Extension] }
        struct Answer: Decodable { let extensions: Nodes<Extension> }
        let list: [Extension]
        if refreshing {
            let answer: Fetched = try await mutate(
                "fetchExtensions", "mutation { fetchExtensions(input: {}) { extensions { \(Extension.fields) } } }")
            list = answer.extensions
        } else {
            let answer: Answer = try await query("{ extensions { nodes { \(Extension.fields) } } }")
            list = answer.extensions.nodes
        }
        return list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func change(_ package: String, _ action: ExtensionAction) async throws {
        try await run("updateExtension", """
            mutation($id: String!, $patch: UpdateExtensionPatchInput!) {
                updateExtension(input: { id: $id, patch: $patch }) { clientMutationId }
            }
            """, ["id": package, "patch": [action.rawValue: true]])
    }

    func stores() async throws -> [ExtensionStore] {
        struct Answer: Decodable { let extensionStores: Nodes<ExtensionStore> }
        let answer: Answer = try await query("{ extensionStores { nodes { indexUrl name } } }")
        return answer.extensionStores.nodes
    }

    func addStore(_ index: String) async throws {
        try await run("addExtensionStore",
                      "mutation($url: String!) { addExtensionStore(input: { indexUrl: $url }) { clientMutationId } }", ["url": index])
    }

    func removeStore(_ index: String) async throws {
        try await run("removeExtensionStore",
                      "mutation($url: String!) { removeExtensionStore(input: { indexUrl: $url }) { clientMutationId } }", ["url": index])
    }
}

/// Whether a manga is 18+. Sources only say it of themselves, and those also have others.
enum Adult {
    static func isAdult(_ genres: [String], _ description: String, sourceIsAdult: Bool) -> Bool {
        let text = description.lowercased()
        // The table of tags of e-hentai and MangaDex, whose sexual ones have these categories.
        return hasAdultGenre(genres) || ["| female |", "| male |", "| mixed |", "censorship", "uncensored", "hentai"].contains { text.contains($0) }
            || sourceIsAdult && genres.contains { clean($0) == "doujinshi" }
    }

    /// Without "Ecchi", which is suggestive and not explicit.
    static func hasAdultGenre(_ genres: [String]) -> Bool { genres.contains { names.contains(clean($0)) } }

    private static let names: Set = ["adult", "adulto", "adultos", "hentai", "smut", "mature", "maduro", "erotica", "erótico", "erotico",
                                     "+18", "18+", "porn", "pornô", "porno", "nsfw", "explicit", "explícito"]
    private static func clean(_ genre: String) -> String { genre.trimmingCharacters(in: .whitespaces).lowercased() }
}
