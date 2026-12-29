import Foundation

/// The same search in every source, some at a time. Those without results, or that failed, go to a
/// summary at the end.
///
/// The number of chapters, the dates and the genres do not come with the results: each manga is asked
/// about once, and only when an option needs it.
@MainActor @Observable final class SearchModel {
    enum Order: CaseIterable { case relevance, chapters, year, updated }

    struct Group: Identifiable {
        let source: Source
        /// In the order of the source.
        let mangas: [SourceManga]
        var id: String { source.id }
    }

    let text: String
    private(set) var groups: [Group] = []
    private(set) var empty: [String] = []
    private(set) var failed: [(source: String, reason: String)] = []
    private(set) var searched = 0
    private(set) var total: Int
    var order = Order.relevance { didSet { ask() } }
    var showsChapters = false { didSet { ask() } }
    var showsAdult: Bool { didSet { filterSources(); ask() } }
    /// What the lists show: all at once when the questions end, so that they do not jump at each answer.
    private var known: [Int: MangaInfo?] = [:]
    private(set) var asked = 0
    private(set) var toAsk = 0

    /// The value is nil when the source did not answer.
    private var infos: [Int: MangaInfo?] = [:]
    @ObservationIgnored private var queue: [Source]
    /// 18+, not searched while they are not to be shown.
    @ObservationIgnored private var held: [Source]
    @ObservationIgnored private var questions: [Int] = []
    @ObservationIgnored private var asking: Set<Int> = []
    @ObservationIgnored private var searchers = 0
    @ObservationIgnored private var askers = 0
    @ObservationIgnored private var isVisible = false
    private let server: Server

    init(_ text: String, in sources: [Source], showsAdult: Bool, server: Server) {
        self.text = text
        self.showsAdult = showsAdult
        self.server = server
        queue = sources.filter { showsAdult || !$0.isNsfw }
        held = sources.filter { !showsAdult && $0.isNsfw }
        total = queue.count
    }

    var isSearching: Bool { searched < total }
    var isAsking: Bool { asked < toAsk }

    /// Nothing new is asked while it is not on the screen.
    func appear() {
        isVisible = true
        search()
        ask()
    }
    func disappear() { isVisible = false }

    // MARK: Sources

    private func search() {
        while isVisible, searchers < 5, !queue.isEmpty {
            searchers += 1
            Task {
                while isVisible, let api = server.api, !queue.isEmpty { await search(queue.removeFirst(), api) }
                searchers -= 1
            }
        }
    }

    private func search(_ source: Source, _ api: API) async {
        do {
            let (mangas, _) = try await api.browse(source.id, .search(text), page: 1)
            if mangas.isEmpty { empty.append(source.name) } else { groups.append(Group(source: source, mangas: mangas)) }
        } catch { failed.append((source.name, error.localizedDescription)) }
        searched += 1
        ask()
    }

    private func filterSources() {
        let before = queue.count
        if showsAdult { (queue, held) = (queue + held, []) } else {
            held += queue.filter(\.isNsfw)
            queue.removeAll(where: \.isNsfw)
        }
        total += queue.count - before
        search()
    }

    /// By reason, as an extension that is down fails in each of its languages.
    var failures: [(reason: String, sources: [String])] {
        var reasons: [(reason: String, sources: [String])] = []
        for (source, reason) in failed {
            if let index = reasons.firstIndex(where: { $0.reason == reason }) { reasons[index].sources.append(source) } else { reasons.append((reason, [source])) }
        }
        return reasons
    }

    // MARK: Questions

    private var needsInfo: Bool { showsChapters || order != .relevance || !showsAdult }

    /// The manga that may be asked about, which makes their sources work: with 18+ hidden, not those that only
    /// an 18+ source found.
    static func askable(_ groups: [(isAdult: Bool, mangas: [Int])], showsAdult: Bool) -> Set<Int> {
        Set(groups.filter { showsAdult || !$0.isAdult }.flatMap(\.mangas))
    }
    private var askable: Set<Int> { Self.askable(groups.map { ($0.source.isNsfw, $0.mangas.map(\.id)) }, showsAdult: showsAdult) }

    private func ask() {
        let askable = askable
        questions.removeAll { !askable.contains($0) }
        if needsInfo {
            let queued = Set(questions)
            questions += groups.flatMap(\.mangas).map(\.id).filter {
                askable.contains($0) && infos[$0] == nil && !queued.contains($0) && !asking.contains($0)
            }.uniqued()
        }
        known = infos
        countQuestions()
        while isVisible, askers < 3, !questions.isEmpty {
            askers += 1
            Task {
                while isVisible, let api = server.api, !questions.isEmpty {
                    let id = questions.removeFirst()
                    asking.insert(id)
                    infos[id] = .some(try? await api.info(ofManga: id))
                    asking.remove(id)
                    asked += 1
                }
                askers -= 1
                countQuestions()
            }
        }
    }

    private func countQuestions() {
        let left = questions.count + asking.count
        if left == 0 { (asked, toAsk, known) = (0, 0, infos) } else { toAsk = asked + left }
    }

    // MARK: Results

    struct Shown {
        var mangas: [SourceManga]
        /// Known to be 18+, waiting to know, and without an answer.
        var adult = 0, waiting = 0, unanswered = 0
    }

    func shown(_ group: Group) -> Shown {
        func info(_ manga: SourceManga) -> MangaInfo? { known[manga.id] ?? nil }
        // With 18+ hidden, a manga appears only when it is known not to be.
        var shown = Shown(mangas: group.mangas.filter { showsAdult || info($0)?.isAdult == false })
        if order != .relevance { shown.mangas = Self.sorted(shown.mangas, order, info) }
        if !showsAdult {
            shown.adult = group.mangas.count { info($0)?.isAdult == true }
            shown.waiting = group.mangas.count { known[$0.id] == nil }
        }
        if needsInfo { shown.unanswered = group.mangas.count { known[$0.id] == .some(nil) } }
        return shown
    }

    func chapterCount(_ manga: SourceManga) -> Int? { showsChapters ? (known[manga.id] ?? nil)?.chapterCount : nil }

    /// From the most, or the newest; those without an answer last, and equal ones in the order of the source.
    static func sorted(_ mangas: [SourceManga], _ order: Order, _ info: (SourceManga) -> MangaInfo?) -> [SourceManga] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        func key(_ manga: SourceManga) -> Int {
            guard let info = info(manga) else { return .min }
            return switch order {
            case .relevance: .min
            case .chapters: info.chapterCount
            case .year: info.firstUpload.map { calendar.component(.year, from: Date(timeIntervalSince1970: Double($0) / 1000)) } ?? .min
            case .updated: info.lastUpload ?? .min
            }
        }
        return mangas.map { ($0, key($0)) }.enumerated()
            .sorted { $0.element.1 != $1.element.1 ? $0.element.1 > $1.element.1 : $0.offset < $1.offset }.map(\.element.0)
    }
}

private extension Array where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
