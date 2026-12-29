import Foundation

struct Nodes<T: Decodable & Sendable>: Decodable, Sendable { let nodes: [T] }

/// The result of a mutation that only has to be there.
struct Done: Decodable {
    private enum Keys: CodingKey {}
    init(from decoder: any Decoder) throws { _ = try decoder.container(keyedBy: Keys.self) }
}

struct SourceName: Decodable, Hashable { let displayName: String }

struct Category: Decodable, Identifiable, Hashable {
    let id: Int
    var name: String
    let order: Int
    /// The one of the server for manga without a category. Not shown.
    let `default`: Bool
}

struct Library: Sendable {
    let categories: [Category]
    let mangas: [LibraryManga]
}

struct LibraryManga: Decodable, Identifiable, Sendable {
    struct Reference: Decodable, Sendable { let id: Int }

    let id: Int
    let title: String
    private let thumbnailUrl: String?
    let unreadCount: Int
    let downloadCount: Int
    private let categories: Nodes<Reference>
    private let source: SourceName?

    var cover: String { coverPath(id, thumbnailUrl) }
    var sourceName: String { source?.displayName ?? "" }
    func isIn(_ category: Int) -> Bool { categories.nodes.contains { $0.id == category } }
    /// Only in the default category of the server.
    var isUncategorized: Bool { categories.nodes.allSatisfy { $0.id == 0 } }
}

struct Manga: Decodable, Identifiable, Sendable {
    let id: Int
    let title: String
    let author: String?
    let artist: String?
    let description: String?
    let genre: [String]
    let status: String
    let realUrl: String?
    var inLibrary: Bool
    private let thumbnailUrl: String?
    private let source: SourceName?

    var cover: String { coverPath(id, thumbnailUrl) }
    var sourceName: String { source?.displayName ?? "" }
    /// Only the web: the address comes from the source.
    var webPage: URL? { realUrl.flatMap(URL.init).flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil } }
    var genres: [String] { genre.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty } }
}

/// Where the reading of a chapter is.
struct ReadingPosition: Decodable, Equatable, Sendable {
    /// From 0.
    var page: Int
    var isRead: Bool

    init(page: Int, isRead: Bool) { (self.page, self.isRead) = (page, isRead) }
    private enum CodingKeys: String, CodingKey { case page = "lastPageRead", isRead }
}

struct Chapter: Decodable, Identifiable, Equatable, Sendable {
    static let fields = "id name sourceOrder uploadDate scanlator isRead isBookmarked isDownloaded lastPageRead"

    let id: Int
    let name: String
    let sourceOrder: Int
    /// In milliseconds since 1970, as text; 0 if unknown.
    private let uploadDate: String
    let scanlator: String?
    var isRead: Bool
    let isBookmarked: Bool
    var isDownloaded: Bool
    var lastPageRead: Int

    var uploaded: Date? { Double(uploadDate).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0 / 1000) : nil } }
    var position: ReadingPosition {
        get { ReadingPosition(page: lastPageRead, isRead: isRead) }
        set { (lastPageRead, isRead) = (newValue.page, newValue.isRead) }
    }
}

/// A manga as it comes with its chapters.
struct MangaReference: Decodable, Sendable {
    let id: Int
    let title: String
    private let thumbnailUrl: String?
    private let inLibraryAt: String?

    var cover: String { coverPath(id, thumbnailUrl) }
    /// In seconds since 1970; 0 if unknown.
    var addedAt: Int { inLibraryAt.flatMap(Int.init) ?? 0 }
    var link: MangaLink { MangaLink(id: id, title: title) }
}

struct HistoryEntry: Decodable, Identifiable, Sendable {
    private enum CodingKeys: CodingKey { case lastReadAt, manga }

    let chapter: Chapter
    let manga: MangaReference
    /// In seconds since 1970.
    let readAt: Int

    var id: Int { manga.id }

    init(from decoder: any Decoder) throws {
        chapter = try Chapter(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        manga = try values.decode(MangaReference.self, forKey: .manga)
        readAt = Int(try values.decode(String.self, forKey: .lastReadAt)) ?? 0
    }
}

/// A chapter as the server answers after changing it.
struct SavedChapter: Decodable {
    let id: Int
    let isRead: Bool
    let lastPageRead: Int
    let pageCount: Int

    static func notSaved(_ chapter: Int) -> APIError {
        APIError(message: String(localized: "The server did not save chapter \(chapter)"))
    }

    /// Suwayomi keeps the page within the chapter, as max(0, min(page, pageCount)); a server that keeps
    /// the page as sent is just as right.
    func check(_ chapter: Int, _ asked: ReadingPosition) throws {
        let kept = max(0, min(asked.page, pageCount))
        guard id == chapter, isRead == asked.isRead, lastPageRead == asked.page || lastPageRead == kept else { throw Self.notSaved(chapter) }
    }
}

func coverPath(_ manga: Int, _ thumbnail: String?) -> String { thumbnail ?? "/api/v1/manga/\(manga)/thumbnail" }
