import Foundation

/// A manga to open, with what is known of it before it loads.
struct MangaLink: Hashable {
    let id: Int
    let title: String
}

/// How a list is: what was loaded stays while it loads again, and if that fails.
enum Loading {
    case never, loading, loaded
    case failed(String)
}

/// Loads something, and only the newest request counts.
@MainActor @Observable class Loader {
    private(set) var loading = Loading.never
    @ObservationIgnored private var number = 0

    /// Returns why it failed, if it was the newest one.
    @discardableResult func load<T>(_ request: () async throws -> T, _ use: (T) -> Void) async -> String? {
        number += 1
        let mine = number
        if case .loaded = loading {} else { loading = .loading }
        do {
            let result = try await request()
            if mine == number {
                use(result)
                loading = .loaded
            }
        } catch {
            guard mine == number else { return nil }
            if case .loaded = loading {} else { loading = .failed(reason(error)) }
            return reason(error)
        }
        return nil
    }

    func reset() {
        number += 1
        loading = .never
    }

    /// What was asked so far will not be used.
    func ignoreLoads() { number += 1 }
}

@MainActor @Observable final class LibraryModel: Loader {
    enum Filter: Hashable { case all, uncategorized, category(Int) }

    private(set) var content = Library(categories: [], mangas: []) { didSet { ids = Set(content.mangas.map(\.id)) } }
    /// Whether a result of a source is in the library: each card asks.
    private(set) var ids: Set<Int> = []
    var search = ""
    var isSearching = false
    var filter = Filter.all
    /// Kept while a chapter is read.
    var scrolled: Int?
    private let server: Server

    init(server: Server) { self.server = server }

    var shown: [LibraryManga] {
        let text = search.trimmingCharacters(in: .whitespaces)
        return content.mangas.filter { matches($0, filter) && (text.isEmpty || $0.title.localizedStandardContains(text)) }
    }

    /// Only if there are categories, and the one of the manga without them only if it has any.
    var filters: [(filter: Filter, name: String, count: Int)] {
        if content.categories.isEmpty { return [] }
        let uncategorized = count(.uncategorized)
        return [(.all, String(localized: "All"), content.mangas.count)]
            + content.categories.map { (.category($0.id), $0.name, count(.category($0.id))) }
            + (uncategorized > 0 ? [(.uncategorized, String(localized: "Uncategorized"), uncategorized)] : [])
    }

    private func count(_ filter: Filter) -> Int { content.mangas.count { matches($0, filter) } }

    private func matches(_ manga: LibraryManga, _ filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .uncategorized: manga.isUncategorized
        case .category(let id): manga.isIn(id)
        }
    }

    func load() async {
        guard let api = server.api else { return }
        await load(api.library) { content = $0 }
        // The category may be gone.
        if filter != .all, !filters.contains(where: { $0.filter == filter }) { filter = .all }
    }

    func clear() {
        content = Library(categories: [], mangas: [])
        (search, filter, scrolled) = ("", .all, nil)
        reset()
    }
}

@MainActor @Observable final class HistoryModel: Loader {
    private(set) var entries: [HistoryEntry] = []
    var scrolled: Int?
    private let server: Server
    private let preferences: Preferences

    init(server: Server, preferences: Preferences) {
        self.server = server
        self.preferences = preferences
    }

    var days: [(day: Date, entries: [HistoryEntry])] {
        Dictionary(grouping: entries) { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double($0.readAt))) }
            .sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    func load() async {
        guard let api = server.api else { return }
        let filter = preferences.historyFilter(on: server.key)
        await load({ try await api.history(isVisible: filter) }) {
            // Something may have been removed meanwhile.
            entries = $0.filter(preferences.historyFilter(on: server.key))
        }
    }

    func remove(_ entry: HistoryEntry) {
        preferences.hide(entry, on: server.key)
        entries.removeAll { $0.id == entry.id }
    }

    func removeAll() {
        preferences.clearHistory(on: server.key)
        entries = []
    }

    func clear() {
        entries = []
        reset()
    }
}

@MainActor @Observable final class DetailsModel: Loader {
    let link: MangaLink
    private(set) var manga: Manga?
    /// From the oldest to the newest.
    private(set) var chapters: [Chapter] = []
    private(set) var isRefreshing = false
    /// The manga going in or out of the library: one at a time.
    private var libraryChange: Task<Void, any Error>?
    var isChangingLibrary: Bool { libraryChange != nil }
    /// What was changed here, in order, once the server confirmed it.
    @ObservationIgnored private var changes: [(DetailsModel) -> Void] = []
    var isNewestFirst = true
    var showsOnlyUnread = false
    private let server: Server
    private let notices: Notices
    private let libraryChanged: () async -> Void

    init(_ link: MangaLink, server: Server, notices: Notices, libraryChanged: @escaping () async -> Void) {
        self.link = link
        self.server = server
        self.notices = notices
        self.libraryChanged = libraryChanged
    }

    var shown: [Chapter] {
        let chapters = showsOnlyUnread ? chapters.filter { !$0.isRead } : chapters
        return isNewestFirst ? chapters.reversed() : chapters
    }

    /// The first one not read; the first of all, to read again, when there is none.
    var next: Int? { chapters.isEmpty ? nil : chapters.firstIndex { !$0.isRead } ?? 0 }

    func load(refreshing: Bool = false) async {
        guard let api = server.api else { return }
        if refreshing { isRefreshing = true }
        defer { if refreshing { isRefreshing = false } }
        let isFirst = manga == nil, changesBefore = changes.count
        let failure = await load({
            let (manga, chapters) = try await api.manga(link.id, refreshing: refreshing)
            // Outside the library, the server only has what the list of the source brought.
            let isIncomplete = chapters.isEmpty || isFirst && !manga.inLibrary
            return isIncomplete && !refreshing ? try await api.manga(link.id, refreshing: true) : (manga, chapters)
        }) {
            (manga, chapters) = $0
            // The answer may have been ready before the changes made since it was asked.
            for change in changes[changesBefore...] { change(self) }
        }
        if manga != nil {
            if let failure { notices.show(String(localized: "Error: \(failure)")) } else if refreshing {
                notices.show(String(localized: "\(chapters.count) chapters"))
            }
        }
    }

    /// Shows a change that the server confirmed, also over an answer that comes later without it.
    private func show(_ change: @escaping (DetailsModel) -> Void) {
        changes.append(change)
        change(self)
    }

    /// By the progress queue: a page saved just before must not undo it.
    func setRead(_ ids: [Int], _ isRead: Bool) async {
        guard let progress = server.progress, !ids.isEmpty else { return }
        await report {
            try await progress.setRead(ids, isRead)
            show { details in
                for index in details.chapters.indices where ids.contains(details.chapters[index].id) {
                    details.chapters[index].position = .init(page: 0, isRead: isRead)
                }
            }
            await libraryChanged()
        }
    }

    func unreadBefore(_ chapter: Chapter) -> [Int] {
        chapters.filter { $0.sourceOrder < chapter.sourceOrder && !$0.isRead }.map(\.id)
    }

    /// Returns whether to ask for its categories: when it was added, and there are any.
    func toggleLibrary() async -> Bool {
        guard let api = server.api, let manga, !isChangingLibrary else { return false }
        let isIn = !manga.inLibrary
        var asks = false
        await report {
            try await setInLibrary(isIn, api)
            notices.show(isIn ? String(localized: "Added to the library") : String(localized: "Removed from the library"))
            await libraryChanged()
            asks = isIn ? try await !api.categories().isEmpty : false
        }
        // It may have been removed meanwhile.
        return asks && self.manga?.inLibrary == true
    }

    private func setInLibrary(_ isIn: Bool, _ api: API) async throws {
        let change = Task {
            defer { libraryChange = nil }
            try await api.setInLibrary(link.id, isIn)
            show { $0.manga?.inLibrary = isIn }
        }
        libraryChange = change
        try await change.value
    }

    // MARK: Downloads

    /// The next ones not read, from the one to read.
    func downloadUnread(_ count: Int = .max) async {
        let ids = chapters.drop(while: \.isRead).filter { !$0.isRead && !$0.isDownloaded }.prefix(count).map(\.id)
        if ids.isEmpty { notices.show(String(localized: "Nothing to download")) } else { await download(ids) }
    }

    /// Adds the manga to the library first, which is how what is downloaded is found again.
    func download(_ ids: [Int]) async {
        // Whether it has to be added is only known after a change being made.
        while let libraryChange { _ = await libraryChange.result }
        guard let api = server.api, let manga else { return }
        let adds = !manga.inLibrary
        await report {
            if adds {
                try await setInLibrary(true, api)
                await libraryChanged()
            }
            do { try await api.enqueueDownloads(ids) } catch {
                guard adds else { throw error }
                return notices.show(String(localized: "Manga added to the library, but the download failed: \(error.localizedDescription)"))
            }
            let queued = String(localized: "\(ids.count) chapters queued for download")
            notices.show(adds ? String(localized: "Manga added to the library. \(queued): follow them in Downloads.") : String(localized: "\(queued): see Downloads"))
        }
    }

    func deleteDownload(_ chapter: Int) async {
        guard let api = server.api else { return }
        await report {
            try await api.deleteDownloads([chapter])
            show { details in
                if let index = details.chapters.firstIndex(where: { $0.id == chapter }) { details.chapters[index].isDownloaded = false }
            }
            notices.show(String(localized: "Download deleted"))
            await libraryChanged()
        }
    }

    private func report(_ change: () async throws -> Void) async {
        do { try await change() } catch { notices.show(String(localized: "Error: \(error.localizedDescription)")) }
    }
}
