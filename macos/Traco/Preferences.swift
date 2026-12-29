import AppKit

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

/// What the app remembers, with the initial values of src/config.rs.
@MainActor struct Preferences {
    static let webtoonWidths = 360.0...2400.0
    static let themeKey = "theme"
    let defaults: UserDefaults

    var mode: ReadingMode {
        get { value("mode") ?? .single }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "mode") }
    }
    var direction: ReadingDirection {
        get { value("direction") ?? .leftToRight }
        nonmutating set { defaults.set(newValue.rawValue, forKey: "direction") }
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
