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
                    ContentUnavailableView("Your library is empty", systemImage: "books.vertical")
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140, maximum: 200), spacing: 16, alignment: .top)], spacing: 20) {
                ForEach(library.shown) { manga in
                    Button { model.libraryPath.append(MangaLink(id: manga.id, title: manga.title)) } label: { card(manga) }
                        .buttonStyle(.plain)
                }
            }
            .scrollTargetLayout()
            .padding()
        }
        .scrollPosition(id: $library.scrolled, anchor: .top)
    }

    private func card(_ manga: LibraryManga) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            CoverView(path: manga.cover, api: model.server.api)
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 4) {
                        if manga.unreadCount > 0 { badge(Text(manga.unreadCount, format: .number), .accentColor) }
                        if manga.downloadCount > 0 { badge(Label("\(manga.downloadCount)", systemImage: "arrow.down.circle"), .black.opacity(0.7)) }
                    }
                    .padding(6)
                }
            Text(verbatim: manga.title).lineLimit(2).multilineTextAlignment(.leading)
            Text(verbatim: manga.sourceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .contentShape(.rect)
        .help(Text(verbatim: manga.title))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: manga.title))
        .accessibilityValue(Text("\(manga.unreadCount) unread"))
    }

    private func badge(_ label: some View, _ color: Color) -> some View {
        label.font(.caption.bold().monospacedDigit()).foregroundStyle(.white).padding(.horizontal, 6).padding(.vertical, 2).background(color, in: .capsule)
    }
}
