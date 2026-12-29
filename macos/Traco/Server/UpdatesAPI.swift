import Foundation

/// A new chapter of the library.
struct UpdateEntry: Decodable, Identifiable, Sendable {
    private enum CodingKeys: CodingKey { case fetchedAt, manga }

    let chapter: Chapter
    let manga: MangaReference
    /// In seconds since 1970.
    let fetchedAt: Int

    var id: Int { chapter.id }

    init(from decoder: any Decoder) throws {
        chapter = try Chapter(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        manga = try values.decode(MangaReference.self, forKey: .manga)
        fetchedAt = Int(try values.decode(String.self, forKey: .fetchedAt)) ?? 0
    }
}

/// How the update of the library is going, in the server.
struct UpdateJobs: Decodable, Equatable, Sendable {
    var isRunning: Bool
    var finishedJobs: Int
    var totalJobs: Int
    /// Left out by the filters of the server.
    var skippedMangasCount: Int
}

struct Downloads: Decodable, Sendable {
    enum State: String, Decodable { case queued = "QUEUED", downloading = "DOWNLOADING", finished = "FINISHED", error = "ERROR" }

    struct Item: Decodable, Identifiable, Sendable {
        struct Reference: Decodable, Sendable {
            let id: Int
            let name: String
        }
        let progress: Double
        let state: State
        let tries: Int
        let chapter: Reference
        let manga: MangaReference
        var id: Int { chapter.id }
    }

    private let state: String
    let queue: [Item]

    var isRunning: Bool { state == "STARTED" }
    var pendingCount: Int { queue.count { $0.state != .finished } }
}

/// The settings of the server that the app shows.
struct ServerSettings: Decodable, Equatable, Sendable {
    var excludeUnreadChapters: Bool
    var excludeNotStarted: Bool
    var excludeCompleted: Bool
    /// Hours between automatic updates; 0 for none.
    var globalUpdateInterval: Double
    var updateMangas: Bool
    var autoDownloadNewChapters: Bool
    var downloadAsCbz: Bool
}

extension API {
    /// New chapters, from the newest: those that came after the manga entered the library, without the
    /// first ones of each manga, which came with it.
    func updates(limit: Int = 200) async throws -> [UpdateEntry] {
        struct Answer: Decodable { let chapters: Nodes<UpdateEntry> }
        let count = 300, margin = 300
        var first: [Int: Int] = [:], asked = Set<Int>(), entries: [UpdateEntry] = []
        for part in 0..<5 {
            let answer: Answer = try await query("""
                query($first: Int!, $offset: Int!) {
                    chapters(filter: { inLibrary: { equalTo: true } }, orderBy: FETCHED_AT, orderByType: DESC, first: $first, offset: $offset) {
                        nodes { \(Chapter.fields) fetchedAt manga { id title thumbnailUrl inLibraryAt } }
                    }
                }
                """, ["first": count, "offset": part * count])
            let found = answer.chapters.nodes.filter { $0.fetchedAt > $0.manga.addedAt + margin }
            // Part by part, so that only the ones that stay count for the limit.
            let new = Set(found.map(\.manga.id)).subtracting(asked)
            asked.formUnion(new)
            first.merge(try await firstFetches(new)) { $1 }
            entries += found.filter { entry in first[entry.manga.id].map { entry.fetchedAt > $0 + margin } ?? true }
            if answer.chapters.nodes.count < count || entries.count >= limit { break }
        }
        return Array(entries.prefix(limit))
    }

    /// When each manga had its first chapters, in seconds since 1970.
    private func firstFetches(_ mangas: Set<Int>) async throws -> [Int: Int] {
        if mangas.isEmpty { return [:] }
        struct Fetched: Decodable { let fetchedAt: String }
        let fields = mangas.map {
            "m\($0): chapters(condition: { mangaId: \($0) }, orderBy: FETCHED_AT, orderByType: ASC, first: 1) { nodes { fetchedAt } }"
        }
        let answer: [String: Nodes<Fetched>] = try await query("{ \(fields.joined(separator: " ")) }")
        return Dictionary(uniqueKeysWithValues: mangas.compactMap { id in
            answer["m\(id)"]?.nodes.first.flatMap { Int($0.fetchedAt) }.map { (id, $0) }
        })
    }

    /// Starts the update of the library. Returns whether the server says that it is running.
    func updateLibrary() async throws -> Bool {
        struct Answer: Decodable {
            struct Status: Decodable { let jobsInfo: Jobs? }
            struct Jobs: Decodable { let isRunning: Bool? }
            let updateStatus: Status?
        }
        let answer: Answer = try await mutate(
            "updateLibrary", "mutation { updateLibrary(input: {}) { updateStatus { jobsInfo { isRunning } } } }")
        return answer.updateStatus?.jobsInfo?.isRunning ?? false
    }

    func updateJobs() async throws -> UpdateJobs {
        struct Answer: Decodable {
            struct Status: Decodable { let jobsInfo: UpdateJobs }
            let libraryUpdateStatus: Status
        }
        let answer: Answer = try await query(
            "{ libraryUpdateStatus { jobsInfo { isRunning finishedJobs totalJobs skippedMangasCount } } }", timeout: 30)
        return answer.libraryUpdateStatus.jobsInfo
    }

    // MARK: Downloads

    func downloads() async throws -> Downloads {
        struct Answer: Decodable { let downloadStatus: Downloads }
        let answer: Answer = try await query("""
            { downloadStatus { state queue { progress state tries chapter { id name } manga { id title thumbnailUrl } } } }
            """, timeout: 30)
        return answer.downloadStatus
    }

    func enqueueDownloads(_ chapters: [Int]) async throws { try await change("enqueueChapterDownloads", chapters) }
    func dequeueDownloads(_ chapters: [Int]) async throws { try await change("dequeueChapterDownloads", chapters) }
    func deleteDownloads(_ chapters: [Int]) async throws { try await change("deleteDownloadedChapters", chapters) }

    private func change(_ name: String, _ chapters: [Int]) async throws {
        // With none, the server waits 30 s for a change that does not come.
        if chapters.isEmpty { return }
        try await run(name, "mutation($ids: [Int!]!) { \(name)(input: { ids: $ids }) { clientMutationId } }", ["ids": chapters])
    }

    func setDownloading(_ isRunning: Bool) async throws {
        let name = isRunning ? "startDownloader" : "stopDownloader"
        try await run(name, "mutation { \(name)(input: {}) { clientMutationId } }")
    }

    func clearDownloads() async throws {
        try await run("clearDownloader", "mutation { clearDownloader(input: {}) { clientMutationId } }")
    }

    // MARK: Settings

    /// The settings, and the version of the server.
    func settings() async throws -> (ServerSettings, String) {
        struct Answer: Decodable {
            struct About: Decodable { let version: String }
            let settings: ServerSettings
            let aboutServer: About
        }
        let answer: Answer = try await query("""
            {
                settings {
                    excludeUnreadChapters excludeNotStarted excludeCompleted globalUpdateInterval updateMangas
                    autoDownloadNewChapters downloadAsCbz
                }
                aboutServer { version }
            }
            """)
        return (answer.settings, answer.aboutServer.version)
    }

    func setSetting(_ key: String, _ value: any Sendable) async throws {
        try await run("setSettings", """
            mutation($s: PartialSettingsTypeInput!) { setSettings(input: { settings: $s }) { clientMutationId } }
            """, ["s": [key: value]])
    }
}
