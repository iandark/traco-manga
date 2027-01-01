import AppKit
import UniformTypeIdentifiers

/// What opens over a section.
enum Destination: Hashable {
    case manga(MangaLink)
    case source(Source, search: String)
    case search(String)
}

/// What the window shows.
@MainActor @Observable final class AppModel {
    enum Screen {
        case browsing
        /// A file, or a chapter: only what is said while it opens differs.
        case opening(String, isChapter: Bool)
        case reading(Reader)
        case failed(Failure)
    }

    struct Failure {
        let name: String
        let reason: String
        let isChapter: Bool
        let retry: () -> Void
    }

    private(set) var screen = Screen.browsing
    private(set) var recent: [URL]
    let server: Server
    let library: LibraryModel
    let updates: UpdatesModel
    let history: HistoryModel
    let sources: SourcesModel
    let downloads: DownloadsModel
    let serverSettings: ServerSettingsModel
    let backup: BackupModel
    let notices: Notices
    let preferences: Preferences
    /// The settings are not what the app opens on.
    var section: AppSection { didSet { if section != .settings { preferences.section = section } } }
    /// What is open over each section.
    private(set) var paths: [AppSection: [Destination]] = [:]
    /// Of what is open, also while a chapter is read.
    @ObservationIgnored private var details: [MangaLink: DetailsModel] = [:]
    @ObservationIgnored private var lists: [Destination: SourceModel] = [:]
    @ObservationIgnored private var searches: [Destination: SearchModel] = [:]
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// The open file, whose access lasts while it is open: the images of a folder are read as needed.
    @ObservationIgnored private var accessed: URL?

    init(preferences: Preferences = Preferences(defaults: .standard), server: Server? = nil) {
        self.preferences = preferences
        let server = server ?? Server(address: preferences.server)
        self.server = server
        let notices = Notices()
        self.notices = notices
        library = LibraryModel(server: server)
        history = HistoryModel(server: server, preferences: preferences)
        sources = SourcesModel(server: server, preferences: preferences, notices: notices)
        serverSettings = ServerSettingsModel(server: server)
        section = preferences.section
        recent = NSDocumentController.shared.recentDocumentURLs
        // They change what the other screens show.
        var reload: () async -> Void = {}
        let changed = { await reload() }
        updates = UpdatesModel(server: server, notices: notices, changed: changed)
        downloads = DownloadsModel(server: server, notices: notices, changed: changed)
        backup = BackupModel(server: server, notices: notices, restored: changed)
        backup.choose = BackupPanels.open
        reload = { [weak self] in await self?.reload() }
    }

    var reader: Reader? { if case .reading(let reader) = screen { reader } else { nil } }
    var isBrowsing: Bool { if case .browsing = screen { true } else { false } }
    /// What the settings of each manga and the history are kept under.
    var serverKey: String { server.key }

    /// The window shows its section before the file that the app was opened with arrives, and that file
    /// does not need the server: until here it was on hold.
    func launched() {
        server.isOnHold = false
        if isBrowsing, section.needsServer { server.start() }
    }

    // MARK: Files

    func open(_ url: URL) {
        close()
        if url.startAccessingSecurityScopedResource() { accessed = url }
        screen = .opening(url.lastPathComponent, isChapter: false)
        opening = Task {
            do {
                let book = try await Book.open(url)
                if Task.isCancelled { return book.close() }
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                recent = NSDocumentController.shared.recentDocumentURLs
                screen = .reading(Reader(book: book, path: url.path, preferences: preferences, close: close))
            } catch {
                if Task.isCancelled { return }
                let reason = (error as? DecoderError)?.text ?? error.localizedDescription
                screen = .failed(Failure(name: url.lastPathComponent, reason: reason, isChapter: false) { self.open(url) })
            }
        }
    }

    /// Back to where it was, also in the middle of opening.
    func close() {
        let chapter = reader?.chapter
        leave()
        screen = .browsing
        guard let chapter, let progress = server.progress else { return }
        // In this order also when the app is ending. The trackers may be slow: nobody waits for them.
        let saved = progress.flush(ofManga: chapter.manga.id)
        progress.track(chapter.manga.id)
        Task { await finished(saved) }
    }

    private func leave() {
        opening?.cancel()
        reader?.end()
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
    }

    func clearRecent() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recent = []
    }

    /// Files and folders in the same panel, which does not need two commands as in Linux.
    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        // With the folder among them, the one that is being shown can be opened too.
        panel.allowedContentTypes = [.folder] + (Self.archiveExtensions + PageNames.imageExtensions).compactMap { UTType(filenameExtension: $0) }
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.open(url) }
        }
    }

    private static let archiveExtensions = ["cbz", "zip", "cbr", "rar", "cb7", "7z", "cbt", "tar", "pdf"]

    // MARK: Chapters

    func read(_ manga: Manga, _ chapters: [Chapter], at index: Int, _ start: ReadingSession.Start = .resume) {
        guard let api = server.api, let progress = server.progress else { return }
        // From another chapter, its name tells that it changed.
        let isNext = reader?.chapter != nil
        leave()
        let chapter = chapters[index]
        screen = .opening(chapter.name, isChapter: true)
        opening = Task {
            do {
                let opened = try await progress.open(chapter)
                if Task.isCancelled { return }
                if opened.pages.isEmpty { throw APIError(message: String(localized: "The chapter has no pages.")) }
                let reading = ChapterReading(manga: manga, chapters: chapters, index: index, opened: opened, start: start, progress: progress) {
                    self.read(manga, $0, at: $1, $2)
                }
                let reader = Reader(book: .chapter(chapter.name, pages: opened.pages, from: api), chapter: reading, server: serverKey,
                                    preferences: preferences, close: close)
                screen = .reading(reader)
                if isNext { reader.notices.show(chapter.name) }
            } catch {
                if Task.isCancelled { return }
                screen = .failed(Failure(name: chapter.name, reason: reason(error), isChapter: true) {
                    self.read(manga, chapters, at: index, start)
                })
            }
        }
    }

    /// From the history and the updates, which do not have the list of chapters.
    func read(_ chapter: Chapter, of manga: MangaReference) {
        guard let api = server.api else { return }
        leave()
        screen = .opening(chapter.name, isChapter: true)
        opening = Task {
            do {
                let (found, chapters) = try await api.manga(manga.id)
                if Task.isCancelled { return }
                guard let index = chapters.firstIndex(where: { $0.id == chapter.id }) else {
                    screen = .browsing
                    return notices.show(String(localized: "This chapter is no longer available"))
                }
                read(found, chapters, at: index)
            } catch {
                if Task.isCancelled { return }
                screen = .failed(Failure(name: chapter.name, reason: reason(error), isChapter: true) { self.read(chapter, of: manga) })
            }
        }
    }

    /// Tells if the progress did not get to the server, and shows the new one.
    private func finished(_ saved: Task<ProgressQueue.Outcome, Never>) async {
        switch await ProgressQueue.outcome(of: saved, within: .seconds(10)) {
        case .saved: break
        case .failed: notices.show(String(localized: "Could not save the reading progress"))
        case .pending, .timedOut: notices.show(String(localized: "The server has not confirmed the reading progress yet"))
        }
        await reload()
    }

    // MARK: What is open

    func path(of section: AppSection) -> [Destination] { paths[section] ?? [] }

    func setPath(_ path: [Destination], of section: AppSection) {
        paths[section] = path
        let open = Set(paths.values.joined())
        details = details.filter { open.contains(.manga($0.key)) }
        lists = lists.filter { open.contains($0.key) }
        searches = searches.filter { open.contains($0.key) }
    }

    /// Out of what is open over the section.
    func back() { setPath(path(of: section).dropLast(), of: section) }

    /// Over what the section shows.
    func open(_ destination: Destination) { setPath(path(of: section) + [destination], of: section) }

    func list(of source: Source, search: String) -> SourceModel {
        let key = Destination.source(source, search: search)
        if let model = lists[key] { return model }
        let model = SourceModel(source, search: search, server: server, notices: notices)
        lists[key] = model
        return model
    }

    func search(_ text: String) -> SearchModel {
        if let model = searches[.search(text)] { return model }
        let model = SearchModel(text, in: sources.searched, showsAdult: sources.showsAdult, server: server)
        searches[.search(text)] = model
        return model
    }

    func searchSources() {
        let text = sources.search.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return }
        if sources.searched.isEmpty { notices.show(String(localized: "No sources installed in the chosen languages")) } else { open(.search(text)) }
    }

    func addToLibrary(_ manga: SourceManga) async {
        guard let api = server.api else { return }
        do {
            try await api.setInLibrary(manga.id, true)
            notices.show(String(localized: "“\(manga.title)” added to the library"))
            await library.load()
        } catch { notices.show(String(localized: "Error adding to the library: \(error.localizedDescription)")) }
    }

    func details(of manga: MangaLink) -> DetailsModel {
        if let model = details[manga] { return model }
        let model = DetailsModel(manga, server: server, notices: notices) { [weak self] in await self?.library.load() }
        details[manga] = model
        return model
    }

    /// The lists, after something that changes them.
    func reload() async {
        guard server.api != nil else { return }
        async let library: Void = library.load()
        async let history: Void = history.load()
        for model in details.values { await model.load() }
        // Many requests: only for those who look at it.
        if case .never = updates.loading {} else { await updates.load() }
        _ = await (library, history)
    }

    /// ⌘R: in a manga, asks its source for new chapters; in the updates, all of them.
    func refresh() {
        Task {
            switch path(of: section).last {
            case .manga(let manga): await details(of: manga).load(refreshing: true)
            case .source(let source, let search): await list(of: source, search: search).reload()
            case .search: break
            case nil:
                switch section {
                case .files, .settings: break
                case .library, .history, .downloads: await reload()
                case .updates: await updates.update()
                case .browse where sources.tab == .extensions: await sources.extensions.load(refreshing: true)
                case .browse: await sources.load()
                }
            }
        }
    }

    /// ⌘F: in the sources when they are on the screen, and otherwise in the library.
    func find() {
        if section == .browse {
            setPath([], of: .browse)
            sources.isSearching = true
        } else {
            section = .library
            setPath([], of: .library)
            library.isSearching = true
        }
    }

    func use(_ address: ServerAddress?) async {
        // A chapter is of the server that it came from; a file goes on.
        switch screen {
        case .reading(let reader) where reader.chapter != nil: close()
        case .opening(_, isChapter: true): close()
        case .failed(let failure) where failure.isChapter: close()
        default: break
        }
        preferences.server = address
        for section in AppSection.allCases { setPath([], of: section) }
        library.clear()
        updates.clear()
        history.clear()
        sources.clear()
        downloads.clear()
        serverSettings.clear()
        backup.clear()
        await server.use(address)
    }
}
