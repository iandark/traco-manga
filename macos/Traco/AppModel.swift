import AppKit
import UniformTypeIdentifiers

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
    let history: HistoryModel
    let notices = Notices()
    let preferences: Preferences
    var section: AppSection { didSet { preferences.section = section } }
    /// The manga open over each section.
    var libraryPath: [MangaLink] = [] { didSet { forgetDetails() } }
    var historyPath: [MangaLink] = [] { didSet { forgetDetails() } }
    @ObservationIgnored private var details: [MangaLink: DetailsModel] = [:]
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// The open file, whose access lasts while it is open: the images of a folder are read as needed.
    @ObservationIgnored private var accessed: URL?

    init(preferences: Preferences = Preferences(defaults: .standard), server: Server? = nil) {
        self.preferences = preferences
        let server = server ?? Server(address: preferences.server)
        self.server = server
        library = LibraryModel(server: server)
        history = HistoryModel(server: server, preferences: preferences)
        section = preferences.section
        recent = NSDocumentController.shared.recentDocumentURLs
    }

    var reader: Reader? { if case .reading(let reader) = screen { reader } else { nil } }
    var isBrowsing: Bool { if case .browsing = screen { true } else { false } }
    /// What the settings of each manga and the history are kept under.
    var serverKey: String { server.key }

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
        if let chapter { Task { await finished(chapter) } }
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
        panel.allowedContentTypes = (Self.archiveExtensions + PageNames.imageExtensions).compactMap { UTType(filenameExtension: $0) }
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

    /// From the history, which does not have the list of chapters.
    func read(_ entry: HistoryEntry) {
        guard let api = server.api else { return }
        leave()
        screen = .opening(entry.chapter.name, isChapter: true)
        opening = Task {
            do {
                let (manga, chapters) = try await api.manga(entry.manga.id)
                if Task.isCancelled { return }
                guard let index = chapters.firstIndex(where: { $0.id == entry.chapter.id }) else {
                    screen = .browsing
                    return notices.show(String(localized: "This chapter is no longer available"))
                }
                read(manga, chapters, at: index)
            } catch {
                if Task.isCancelled { return }
                screen = .failed(Failure(name: entry.chapter.name, reason: reason(error), isChapter: true) { self.read(entry) })
            }
        }
    }

    /// Tells if the progress did not get to the server, and shows the new one.
    private func finished(_ chapter: ChapterReading) async {
        switch await server.progress?.outcome(ofManga: chapter.manga.id, within: .seconds(10)) {
        case .saved, nil: break
        case .failed: notices.show(String(localized: "Could not save the reading progress"))
        case .pending, .timedOut: notices.show(String(localized: "The server has not confirmed the reading progress yet"))
        }
        await reload()
    }

    // MARK: Server

    func details(of manga: MangaLink) -> DetailsModel {
        if let model = details[manga] { return model }
        let model = DetailsModel(manga, server: server, notices: notices) { [weak self] in await self?.library.load() }
        details[manga] = model
        return model
    }

    private func forgetDetails() { details = details.filter { libraryPath.contains($0.key) || historyPath.contains($0.key) } }

    /// The lists, after something that changes them.
    func reload() async {
        guard server.api != nil else { return }
        async let library: Void = library.load()
        async let history: Void = history.load()
        for model in details.values { await model.load() }
        _ = await (library, history)
    }

    /// ⌘R: in a manga, asks its source for new chapters.
    func refresh() {
        let path = section == .library ? libraryPath : historyPath
        Task {
            if section != .files, let manga = path.last { await details(of: manga).load(refreshing: true) } else { await reload() }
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
        libraryPath = []
        historyPath = []
        library.clear()
        history.clear()
        await server.use(address)
    }
}
