import SwiftUI

/// The lists of a source, that go on as they are scrolled.
struct SourceView: View {
    let model: AppModel
    @Bindable var list: SourceModel

    var body: some View {
        Page(model, Text(verbatim: list.source.name), Text(verbatim: Language.name(list.source.lang))) {
            SearchField(prompt: "Search this source", text: $list.search) { Task { await list.searchTyped() } }
                .frame(minWidth: 110, idealWidth: 260, maxWidth: 260)
        } content: {
            ServerGate(model.server) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        choice("Popular", .popular)
                        if list.source.supportsLatest { choice("Latest", .latest) }
                        Spacer()
                    }
                    .padding(EdgeInsets(top: 2, leading: 14, bottom: 10, trailing: 14))
                    LoadedView(loader: list, load: list.load) {
                        if list.mangas.isEmpty { StatusPage("Nothing found", icon: "magnifyingglass") } else {
                            CardGrid(scrolled: $list.scrolled, isLoadingMore: list.isLoadingMore) {
                                ForEach(list.mangas) { manga in ResultCard(model: model, manga: manga).onAppear { list.shows(manga) } }
                            }
                        }
                    }
                }
            }
        }
    }

    private func choice(_ name: LocalizedStringKey, _ kind: SourceList) -> some View {
        TabButton(name: Text(name), isOn: list.list == kind) { Task { await list.show(kind) } }
    }
}

/// The results of every source.
struct SearchView: View {
    let model: AppModel
    @Bindable var search: SearchModel
    @State private var showsOptions = false

    var body: some View {
        Page(model, Text(verbatim: "“\(search.text)”"), Text("Global search")) {
            IconButton("Result options", "sidebar.right", isOn: showsOptions) { showsOptions.toggle() }.disabled(search.isSearching)
        } content: {
            SidePanel(isShown: showsOptions) { results } options: { options }
        }
        .onAppear(perform: search.appear)
        .onDisappear(perform: search.disappear)
    }

    private var results: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(search.groups) { group in
                    let shown = search.shown(group)
                    if !shown.mangas.isEmpty { row(group, shown) }
                }
                if search.isSearching {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Searching \(search.total - search.searched) of \(search.total) sources…").foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    .frame(maxWidth: .infinity)
                }
                summary.font(.small).foregroundStyle(.secondary).textSelection(.enabled).padding(EdgeInsets(top: 12, leading: 20, bottom: 24, trailing: 20))
            }
        }
    }

    private func row(_ group: SearchModel.Group, _ shown: SearchModel.Shown) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                IconView(path: group.source.iconUrl, api: model.server.api)
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: group.source.name).font(.strong).accessibilityAddTraits(.isHeader)
                    Text(verbatim: caption(group, shown)).font(.small).foregroundStyle(.secondary)
                }
                Spacer()
                IconButton("See all from this source", "chevron.right", isRound: true) { model.open(.source(group.source, search: search.text)) }
            }
            .padding(EdgeInsets(top: 10, leading: 20, bottom: 0, trailing: 14))
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(shown.mangas) { manga in
                        ResultCard(model: model, manga: manga, caption: search.chapterCount(manga).map { String(localized: "\($0) chapters") } ?? "")
                    }
                }
                .padding(EdgeInsets(top: 8, leading: 20, bottom: 16, trailing: 20))
            }
            .frame(height: Covers.card.height + 24)
        }
    }

    private func caption(_ group: SearchModel.Group, _ shown: SearchModel.Shown) -> String {
        var text = Language.name(group.source.lang) + " · " + String(localized: "\(shown.mangas.count) results")
        if shown.adult > 0 { text += " (" + String(localized: "\(shown.adult) 18+ hidden") + ")" }
        if shown.waiting > 0 { text += " · " + String(localized: "\(shown.waiting) awaiting the 18+ check") }
        if shown.unanswered > 0 { text += " · " + String(localized: "\(shown.unanswered) with no response from the source") }
        return text
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !search.isSearching, !search.isAsking, search.groups.allSatisfy({ search.shown($0).mangas.isEmpty }) { Text("No source found any results.") }
            if !search.empty.isEmpty { Text("No results: \(search.empty.joined(separator: ", "))") }
            if !search.failures.isEmpty {
                Text("With errors:")
                ForEach(search.failures, id: \.reason) { Text(verbatim: "•  \($0.sources.joined(separator: ", ")): \($0.reason)") }
            }
        }
    }

    @ViewBuilder private var options: some View {
        BoxGroup("Display") {
            SwitchRow("Show chapter count", "Looks up the chapters of each result", isOn: $search.showsChapters)
            SwitchRow("Show 18+ content", "Manga with adult genres (Adult, Hentai, Smut…)", isOn: $search.showsAdult)
        }
        BoxGroup("Sorting", "Within each source. Manga that did not respond within 20 s go last, and stay hidden while 18+ content is hidden.") {
            PickerRow("Sort by", value: $search.order) { ForEach(SearchModel.Order.allCases, id: \.self) { Text($0.name) } }
            if search.isAsking {
                Row("Looking up the results…") {
                    Text("\(search.asked) of \(search.toAsk)").foregroundStyle(.secondary)
                    ProgressView().controlSize(.small)
                }
            }
        }
    }
}

private extension SearchModel.Order {
    var name: LocalizedStringKey {
        switch self {
        case .relevance: "Relevance"
        case .chapters: "Number of chapters"
        case .year: "Release year"
        case .updated: "Last updated"
        }
    }
}
