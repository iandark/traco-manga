import Foundation

/// The sources and the extensions, and which of them are shown.
@MainActor @Observable final class SourcesModel: Loader {
    enum Tab: Hashable { case sources, extensions }

    private(set) var sources: [Source] = []
    var tab = Tab.sources
    /// To search in every source.
    var search = ""
    var isSearching = false
    var languages: Set<String> { didSet { preferences.languages = languages } }
    var showsAdult: Bool { didSet { preferences.showsAdult = showsAdult } }
    let extensions: ExtensionsModel
    private let server: Server
    private let preferences: Preferences

    init(server: Server, preferences: Preferences, notices: Notices) {
        self.server = server
        self.preferences = preferences
        languages = preferences.languages
        showsAdult = preferences.showsAdult
        extensions = ExtensionsModel(server: server, notices: notices)
    }

    func isEnabled(_ language: String) -> Bool { Language.always.contains(language) || languages.contains(language) }

    /// The local one first, and then by language.
    var groups: [(language: String, sources: [Source])] {
        let shown = sources.filter { isEnabled($0.lang) && (showsAdult || !$0.isNsfw) }
        let local = shown.filter(\.isLocal)
        return (local.isEmpty ? [] : [(Language.name("localsourcelang"), local)])
            + Dictionary(grouping: shown.filter { !$0.isLocal }) { Language.name($0.lang) }
                .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map { ($0.key, $0.value) }
    }

    /// Also those 18+, which the search holds back while they are not to be shown.
    var searched: [Source] { sources.filter { !$0.isLocal && isEnabled($0.lang) } }

    /// Those chosen first. The ones known are of the sources and of the extensions.
    var knownLanguages: [String] {
        languages.union(sources.map(\.lang)).union(extensions.extensions.map(\.lang)).subtracting(Language.always).sorted {
            languages.contains($0) != languages.contains($1) ? languages.contains($0)
                : Language.name($0).localizedStandardCompare(Language.name($1)) == .orderedAscending
        }
    }

    func load() async {
        guard let api = server.api else { return }
        await load(api.sources) { sources = $0 }
    }

    func clear() {
        (sources, search) = ([], "")
        reset()
        extensions.clear()
    }
}

@MainActor @Observable final class ExtensionsModel: Loader {
    private(set) var extensions: [Extension] = []
    private(set) var stores: [ExtensionStore] = []
    /// Being installed, updated or removed.
    private(set) var busy: Set<String> = []
    private(set) var isRefreshing = false
    var filter = ""
    private let server: Server
    private let notices: Notices

    init(server: Server, notices: Notices) {
        self.server = server
        self.notices = notices
    }

    /// Those installed are shown whatever their language; the others, if `isShown`.
    func groups(_ isShown: (Extension) -> Bool) -> [(name: String, extensions: [Extension])] {
        let text = filter.trimmingCharacters(in: .whitespaces)
        let found = extensions.filter { text.isEmpty || $0.name.localizedStandardContains(text) || $0.pkgName.contains(text.lowercased()) }
        return [(String(localized: "Updates"), found.filter { $0.isInstalled && $0.hasUpdate }),
                (String(localized: "Installed"), found.filter { $0.isInstalled && !$0.hasUpdate }),
                (String(localized: "Available"), found.filter { !$0.isInstalled && isShown($0) })].filter { !$0.1.isEmpty }
    }

    func load() async { await load(refreshing: false) }

    func load(refreshing: Bool) async {
        guard let api = server.api else { return }
        if refreshing { isRefreshing = true }
        defer { if refreshing { isRefreshing = false } }
        let failure = await load({
            let stores = try await api.stores()
            var extensions = try await api.extensions(refreshing: refreshing)
            // The server knows none until it reads the repositories.
            if extensions.isEmpty, !stores.isEmpty, !refreshing { extensions = try await api.extensions(refreshing: true) }
            return (stores, extensions)
        }) { (stores, extensions) = $0 }
        guard refreshing else { return }
        let updates = extensions.count { $0.isInstalled && $0.hasUpdate }
        if let failure { notices.show(String(localized: "Error: \(failure)")) } else {
            notices.show(updates == 0 ? String(localized: "Extensions are up to date") : String(localized: "\(updates) updates available"))
        }
    }

    /// Returns whether it was done.
    func change(_ item: Extension, _ action: ExtensionAction) async -> Bool {
        guard let api = server.api, busy.insert(item.id).inserted else { return false }
        defer { busy.remove(item.id) }
        do {
            try await api.change(item.pkgName, action)
        } catch {
            notices.show("\(item.name): \(error.localizedDescription)")
            return false
        }
        await load()
        let text = switch action {
        case .install: String(localized: "\(item.name) installed")
        case .update: String(localized: "\(item.name) updated")
        case .uninstall: String(localized: "\(item.name) removed")
        }
        notices.show(text)
        return true
    }

    /// Adds or removes a repository, and reads them all again.
    func changeStore(_ index: String, adding: Bool) async throws {
        guard let api = server.api else { throw ServerGone() }
        if adding { try await api.addStore(index) } else { try await api.removeStore(index) }
        await load(refreshing: true)
    }

    func clear() {
        (extensions, stores, filter) = ([], [], "")
        reset()
    }
}

struct ServerGone: LocalizedError {
    var errorDescription: String? { String(localized: "The server is not running") }
}

/// One source: its lists, page after page.
@MainActor @Observable final class SourceModel: Loader {
    /// Pages in a row with nothing new after which the list ends.
    nonisolated static let maxRepeats = 3

    let source: Source
    private(set) var list = SourceList.popular
    private(set) var mangas: [SourceManga] = []
    private(set) var isLoadingMore = false
    var search: String
    /// Kept while a chapter is read.
    var scrolled: Int?
    private let server: Server
    private let notices: Notices
    private var results = Results()

    /// What the pages bring, without what they repeat.
    struct Results {
        private var seen = Set<Int>()
        private var repeats = 0
        private(set) var nextPage = 1
        private(set) var hasMore = true

        /// A page with only repeated manga does not end the list while the source says that there is more: only
        /// some in a row, so that a source that always sends the same one does not go on forever.
        mutating func add(_ page: [SourceManga], hasNext: Bool) -> [SourceManga] {
            let new = page.filter { seen.insert($0.id).inserted }
            repeats = new.isEmpty ? repeats + 1 : 0
            nextPage += 1
            hasMore = hasNext && repeats < SourceModel.maxRepeats
            return new
        }

        mutating func end() { hasMore = false }
    }

    init(_ source: Source, search: String, server: Server, notices: Notices) {
        self.source = source
        self.search = search
        self.server = server
        self.notices = notices
        if !search.isEmpty { list = .search(search) }
    }

    /// The first time that it is shown.
    func load() async {
        if case .loaded = loading { return }
        await show(list)
    }

    func show(_ list: SourceList) async {
        self.list = list
        if case .search = list {} else { search = "" }
        reset()
        (mangas, results, scrolled, isLoadingMore) = ([], Results(), nil, false)
        await more()
    }

    func searchTyped() async {
        let text = search.trimmingCharacters(in: .whitespaces)
        await show(text.isEmpty ? .popular : .search(text))
    }

    func reload() async { await show(list) }

    /// Called as the end of the list gets near.
    func shows(_ manga: SourceManga) {
        guard !isLoadingMore, results.hasMore, mangas.suffix(24).contains(where: { $0.id == manga.id }) else { return }
        Task { await more() }
    }

    private func more() async {
        guard let api = server.api, !isLoadingMore else { return }
        isLoadingMore = true
        let isFirst = mangas.isEmpty
        var isCurrent = false
        // On from the pages with nothing new.
        repeat {
            isCurrent = false
            let page = results.nextPage, before = mangas.count
            let failure = await load({ try await api.browse(source.id, list, page: page) }) { found, hasNext in
                mangas += results.add(found, hasNext: hasNext)
                isCurrent = true
            }
            if let failure {
                results.end()
                isLoadingMore = false
                if !isFirst { notices.show(String(localized: "Error: \(failure)")) }
            }
            if mangas.count > before { break }
        } while isCurrent && results.hasMore
        if isCurrent { isLoadingMore = false }
    }
}

enum Language {
    /// Extensions of many languages, and the local source.
    static let always: Set = ["all", "other", "localsourcelang"]

    /// In the language of the app, by the system.
    static func name(_ code: String) -> String {
        switch code {
        case "all": return String(localized: "Multilingual")
        case "other": return String(localized: "Other")
        case "localsourcelang": return String(localized: "Local")
        default:
            let app = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
            let name = app.localizedString(forIdentifier: code) ?? code
            return name.prefix(1).uppercased(with: app) + name.dropFirst()
        }
    }

    /// That of the app, English and that of the system.
    static var initial: Set<String> {
        let app: Set<String> = switch Bundle.main.preferredLocalizations.first?.prefix(2) {
        case "pt": ["pt-BR", "pt", "en"]
        case "es": ["es", "es-419", "en"]
        default: ["en"]
        }
        return app.union(Locale.current.language.languageCode.map { [$0.identifier] } ?? [])
    }
}
