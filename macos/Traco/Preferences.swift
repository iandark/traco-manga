import AppKit

/// What the sidebar has: what the one of Linux has, and the files, which need no server.
enum AppSection: String, CaseIterable {
    case library, updates, history, browse, downloads, files, settings

    var needsServer: Bool { self != .files && self != .settings }
}

enum ReadingMode: String, CaseIterable { case single, double, webtoon }
enum ReadingDirection: String { case leftToRight, rightToLeft }
enum PageFit: String, CaseIterable { case page, width, height, original }
enum Theme: String, CaseIterable {
    case system, light, dark

    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// What the app remembers, with the initial values of linux/src/config.rs.
@MainActor struct Preferences {
    static let webtoonWidths = 360.0...2400.0
    static let themeKey = "theme"
    /// Dark until another one is chosen, as in Linux.
    static let initialTheme = Theme.dark
    let defaults: UserDefaults

    var mode: ReadingMode {
        get { value("mode") ?? .single }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "mode") }
    }
    var direction: ReadingDirection {
        get { value("direction") ?? .leftToRight }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "direction") }
    }
    /// Mode and direction chosen for a manga; until then, those of its genres.
    func style(of manga: Manga, on server: String) -> (ReadingMode, ReadingDirection) {
        let saved = (styles[Self.key(manga.id, server)] ?? "").split(separator: " ").map(String.init)
        if saved.count == 2, let mode = ReadingMode(rawValue: saved[0]), let direction = ReadingDirection(rawValue: saved[1]) {
            return (mode, direction)
        }
        let isVertical = manga.genre.contains { genre in
            ["manhwa", "manhua", "webtoon", "long strip", "full color"].contains { genre.lowercased().contains($0) }
        }
        return isVertical ? (.webtoon, .leftToRight) : (.single, .rightToLeft)
    }
    func setStyle(_ mode: ReadingMode, _ direction: ReadingDirection, of manga: Manga, on server: String) {
        var styles = styles
        styles[Self.key(manga.id, server)] = "\(mode.rawValue) \(direction.rawValue)"
        defaults.set(styles, forKey: "mangaStyles")
    }
    private var styles: [String: String] { defaults.dictionary(forKey: "mangaStyles") as? [String: String] ?? [:] }
    /// The numbers of the manga are other ones in each server.
    private nonisolated static func key(_ manga: Int, _ server: String) -> String { "\(manga) \(server)" }

    /// The server does not delete its history: removing hides what was read until then.
    /// The rule as it is now, to use while the history is read.
    func historyFilter(on server: String) -> @Sendable (HistoryEntry) -> Bool {
        let hidden = hidden
        return { $0.readAt > max(hidden[server] ?? 0, hidden[Self.key($0.manga.id, server)] ?? 0) }
    }
    func hide(_ entry: HistoryEntry, on server: String) { hide(Self.key(entry.manga.id, server), until: entry.readAt) }
    func clearHistory(on server: String) { hide(server, until: Int(Date.now.timeIntervalSince1970)) }
    private func hide(_ key: String, until time: Int) {
        var hidden = hidden
        hidden[key] = time
        defaults.set(hidden, forKey: "historyHidden")
    }
    private var hidden: [String: Int] { defaults.dictionary(forKey: "historyHidden") as? [String: Int] ?? [:] }

    var section: AppSection {
        get { value("section") ?? .files }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "section") }
    }

    /// Of the sources and of the extensions shown.
    var languages: Set<String> {
        get { defaults.stringArray(forKey: "languages").map(Set.init) ?? Language.initial }
        nonmutating set { defaults.set(newValue.sorted(), forKey: "languages") }
    }
    var showsAdult: Bool {
        get { defaults.bool(forKey: "showsAdult") }
        nonmutating set { defaults.set(newValue, forKey: "showsAdult") }
    }

    /// Nil for the included server.
    var server: ServerAddress? {
        get {
            guard let url = defaults.string(forKey: "server") else { return nil }
            return try? ServerAddress(typed: url, user: defaults.string(forKey: "serverUser") ?? "")
        }
        nonmutating set {
            defaults.set(newValue?.url, forKey: "server")
            defaults.set(newValue?.user, forKey: "serverUser")
        }
    }

    var fit: PageFit {
        get { value("fit") ?? .page }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "fit") }
    }
    var webtoonWidth: Double {
        get { (defaults.object(forKey: "webtoonWidth") as? Double ?? 760).clamped(to: Self.webtoonWidths) }
        nonmutating set { defaults.set(newValue, forKey: "webtoonWidth") }
    }

    /// The last page seen of a file or folder, by its path.
    func page(of path: String) -> Int? { pages[path] }
    func setPage(_ page: Int, of path: String) {
        var pages = pages
        pages[path] = page
        defaults.set(pages, forKey: "pages")
    }

    private var pages: [String: Int] { defaults.dictionary(forKey: "pages") as? [String: Int] ?? [:] }
    private func value<T: RawRepresentable<String>>(_ key: String) -> T? {
        guard let text = defaults.string(forKey: key) else { return nil }
        return T(rawValue: text)
    }
}

extension Comparable {
    func clamped(to range: ClosedRange<Self>) -> Self { min(max(self, range.lowerBound), range.upperBound) }
}
