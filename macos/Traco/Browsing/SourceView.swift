import SwiftUI

/// The lists of a source, that go on as they are scrolled.
struct SourceView: View {
    let model: AppModel
    @Bindable var list: SourceModel

    var body: some View {
        LoadedView(loader: list, load: list.load) {
            if list.mangas.isEmpty { ContentUnavailableView("Nothing found", systemImage: "magnifyingglass") } else { grid }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack {
                choice("Popular", .popular)
                if list.source.supportsLatest { choice("Latest", .latest) }
                Spacer()
                Text(verbatim: Language.name(list.source.lang)).font(.caption).foregroundStyle(.secondary)
            }
            .bar()
        }
        .searchable(text: $list.search, prompt: "Search this source")
        .onSubmit(of: .search) { Task { await list.searchTyped() } }
    }

    private func choice(_ name: LocalizedStringKey, _ kind: SourceList) -> some View {
        Toggle(name, isOn: Binding { list.list == kind } set: { _ in Task { await list.show(kind) } }).toggleStyle(.button)
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: cardColumns, spacing: 20) {
                ForEach(list.mangas) { manga in ResultCard(model: model, manga: manga).onAppear { list.shows(manga) } }
            }
            .scrollTargetLayout()
            .padding()
            if list.isLoadingMore { ProgressView().controlSize(.small).padding(.bottom) }
        }
        .scrollPosition(id: $list.scrolled, anchor: .top)
    }
}

/// The results of every source.
struct SearchView: View {
    let model: AppModel
    @Bindable var search: SearchModel
    @State private var showsOptions = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                ForEach(search.groups) { group in
                    let shown = search.shown(group)
                    if !shown.mangas.isEmpty { row(group, shown) }
                }
                if search.isSearching {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Searching \(search.total - search.searched) of \(search.total) sources…").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
                summary.font(.callout).foregroundStyle(.secondary).textSelection(.enabled).padding(.horizontal)
            }
            .padding(.vertical)
        }
        .toolbar {
            Button("Result options", systemImage: "line.3.horizontal.decrease.circle") { showsOptions.toggle() }
                .help("Result options").disabled(search.isSearching)
                .popover(isPresented: $showsOptions, arrowEdge: .bottom) { options }
        }
        .onAppear(perform: search.appear)
        .onDisappear(perform: search.disappear)
    }

    private func row(_ group: SearchModel.Group, _ shown: SearchModel.Shown) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { model.open(.source(group.source, search: search.text)) } label: {
                HStack {
                    IconView(path: group.source.iconUrl, api: model.server.api)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            Text(verbatim: group.source.name).font(.headline)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }
                        Text(verbatim: caption(group, shown)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain).help("See all from this source").padding(.horizontal)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(shown.mangas) { manga in
                        ResultCard(model: model, manga: manga, caption: search.chapterCount(manga).map { String(localized: "\($0) chapters") } ?? "")
                            .frame(width: 130)
                    }
                }
                .padding(.horizontal)
            }
            .frame(height: 250)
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

    private var options: some View {
        Form {
            Section("Display") {
                Toggle(isOn: $search.showsChapters) {
                    Text("Show chapter count")
                    Text("Looks up the chapters of each result")
                }
                Toggle(isOn: $search.showsAdult) {
                    Text("Show 18+ content")
                    Text("Manga with adult genres (Adult, Hentai, Smut…)")
                }
            }
            Section {
                Picker("Sort by", selection: $search.order) { ForEach(SearchModel.Order.allCases, id: \.self) { Text($0.name) } }
                if search.isAsking {
                    LabeledContent("Looking up the results…") { Text("\(search.asked) of \(search.toAsk)") }
                }
            } footer: {
                Text("Within each source. Manga that did not respond within 20 s go last, and stay hidden while 18+ content is hidden.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .formStyle(.grouped)
        .frame(width: 340, height: 330)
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
