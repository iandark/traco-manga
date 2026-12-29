import SwiftUI

struct LibraryView: View {
    let model: AppModel
    @Bindable var library: LibraryModel
    @State private var managesCategories = false

    var body: some View {
        LoadedView(loader: library, load: library.load) {
            VStack(spacing: 0) {
                if !library.filters.isEmpty { filters }
                if library.content.mangas.isEmpty {
                    ContentUnavailableView("Your library is empty", systemImage: "books.vertical", description: Text("Use Browse to add manga."))
                } else if library.shown.isEmpty {
                    ContentUnavailableView("Nothing found", systemImage: "magnifyingglass",
                                           description: Text("No manga in this category matches your search."))
                } else {
                    grid
                }
            }
        }
        .searchable(text: $library.search, isPresented: $library.isSearching, prompt: "Search the library")
        .toolbar {
            Button("Reload", systemImage: "arrow.clockwise", action: model.refresh).help("Reload  (⌘R)")
            Button("Manage categories", systemImage: "folder.badge.gearshape") { managesCategories = true }.help("Manage categories")
        }
        .sheet(isPresented: $managesCategories) {
            if let api = model.server.api { ManageCategories(api: api) { await library.load() } }
        }
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack {
                ForEach(library.filters, id: \.filter) { filter in
                    Toggle(isOn: Binding { library.filter == filter.filter } set: { _ in library.filter = filter.filter }) {
                        Text(verbatim: "\(filter.name)  \(filter.count)")
                    }
                    .toggleStyle(.button)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: cardColumns, spacing: 20) {
                ForEach(library.shown) { manga in
                    Button { model.open(.manga(MangaLink(id: manga.id, title: manga.title))) } label: { card(manga) }
                        .buttonStyle(.plain)
                }
            }
            .scrollTargetLayout()
            .padding()
        }
        .scrollPosition(id: $library.scrolled, anchor: .top)
    }

    private func card(_ manga: LibraryManga) -> some View {
        Card(title: manga.title, caption: manga.sourceName, cover: manga.cover, api: model.server.api) {
            HStack(spacing: 4) {
                if manga.unreadCount > 0 { Badge(isAccent: true) { Text(manga.unreadCount, format: .number) } }
                if manga.downloadCount > 0 { Badge { Label("\(manga.downloadCount)", systemImage: "arrow.down.circle") } }
            }
        }
        .accessibilityValue(Text("\(manga.unreadCount) unread"))
    }
}

let cardColumns = [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 16, alignment: .top)]

/// A manga in a grid or in a row.
struct Card<Badges: View>: View {
    let title: String
    let caption: String
    let cover: String
    let api: API?
    @ViewBuilder let badges: Badges

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CoverView(path: cover, api: api).overlay(alignment: .topLeading) { badges.padding(6) }
            Text(verbatim: title).lineLimit(2).multilineTextAlignment(.leading)
            if !caption.isEmpty { Text(verbatim: caption).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        .contentShape(.rect)
        .help(Text(verbatim: title))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: title))
    }
}

struct Badge<Content: View>: View {
    var isAccent = false
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        content.font(.caption.bold().monospacedDigit()).foregroundStyle(isAccent ? palette?.onAccent ?? .white : .white)
            .padding(.horizontal, 6).padding(.vertical, 2).background(isAccent ? palette?.accent ?? .accentColor : .black.opacity(0.7), in: .capsule)
    }
}

/// A result of a source: tells whether it is in the library, and adds it.
struct ResultCard: View {
    let model: AppModel
    let manga: SourceManga
    var caption = ""
    @State private var isAdding = false

    var body: some View {
        let isInLibrary = model.library.ids.contains(manga.id)
        Button { model.open(.manga(manga.link)) } label: {
            Card(title: manga.title, caption: caption, cover: manga.cover, api: model.server.api) {
                if isInLibrary { Badge { Label("In library", systemImage: "star.fill") } }
            }
        }
        .buttonStyle(.plain)
        .opacity(isInLibrary ? 0.6 : 1)
        .overlay(alignment: .topTrailing) {
            if !isInLibrary {
                Button("Add to library", systemImage: "plus", action: add).labelStyle(.iconOnly).buttonStyle(.bordered).buttonBorderShape(.circle)
                    .background(.regularMaterial, in: .circle).padding(6).help("Add to library").disabled(isAdding)
            }
        }
        .contextMenu { if !isInLibrary { Button("Add to library", action: add) } }
    }

    private func add() {
        isAdding = true
        Task {
            await model.addToLibrary(manga)
            isAdding = false
        }
    }
}
