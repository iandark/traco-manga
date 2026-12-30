import SwiftUI

struct LibraryView: View {
    let model: AppModel
    @Bindable var library: LibraryModel
    @State private var managesCategories = false

    var body: some View {
        Page(model, Text("Library")) {
            IconButton("Open…", "folder", help: "Open a comic  (⌘O)", action: model.chooseFile)
            SearchField(prompt: "Search the library", text: $library.search, isAsked: $library.isSearching)
                .frame(minWidth: 110, idealWidth: 300, maxWidth: 300).disabled(library.content.mangas.isEmpty)
            IconButton("Manage categories", "list.bullet") { managesCategories = true }.disabled(model.server.api == nil)
            IconButton("Reload", "arrow.clockwise", help: "Reload  (⌘R)", action: model.refresh).disabled(model.server.api == nil)
        } content: {
            ServerGate(model.server) {
                LoadedView(loader: library, load: library.load) {
                    VStack(spacing: 0) {
                        if !library.filters.isEmpty { filters }
                        if library.content.mangas.isEmpty {
                            StatusPage("Your library is empty", icon: "square.grid.2x2.fill", "Use Browse to add manga.")
                        } else if library.shown.isEmpty {
                            StatusPage("Nothing found", icon: "magnifyingglass", "No manga in this category matches your search.")
                        } else {
                            grid
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $managesCategories) {
            if let api = model.server.api { ManageCategories(api: api) { await library.load() } }
        }
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(library.filters, id: \.filter) { filter in
                    TabButton(name: Text(verbatim: filter.name), count: filter.count, isOn: library.filter == filter.filter) { library.filter = filter.filter }
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 2)
            .padding(.bottom, 10)
        }
    }

    private var grid: some View {
        CardGrid(scrolled: $library.scrolled) {
            ForEach(library.shown) { manga in
                Button { model.open(.manga(MangaLink(id: manga.id, title: manga.title))) } label: {
                    Card(title: manga.title, source: manga.sourceName, cover: manga.cover, api: model.server.api) {
                        if manga.unreadCount > 0 { Badge(color: .accent) { Text(manga.unreadCount, format: .number) } }
                        if manga.downloadCount > 0 { Badge(color: .downloaded) { Text(manga.downloadCount, format: .number) } }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityValue(Text("\(manga.unreadCount) unread"))
            }
        }
    }
}

/// Cards in as many columns as fit, made as they come on the screen.
struct CardGrid<Cards: View>: View {
    @Binding var scrolled: Int?
    var isLoadingMore = false
    @ViewBuilder let cards: Cards

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: Covers.card.width + 8), spacing: 0)], spacing: 16) { cards }
                .scrollTargetLayout()
                .padding(EdgeInsets(top: 16, leading: 16, bottom: 32, trailing: 16))
            if isLoadingMore { ProgressView().controlSize(.small).padding(.bottom) }
        }
        .scrollPosition(id: $scrolled, anchor: .top)
    }
}

/// A manga in a grid or in a row: its cover, with its title over it.
struct Card<Badges: View>: View {
    let title: String
    var caption = ""
    var source = ""
    let cover: String
    let api: API?
    var isDimmed = false
    @ViewBuilder let badges: Badges
    @State private var isOver = false
    @Environment(\.palette) private var palette

    var body: some View {
        CoverView(path: cover, api: api)
            .opacity(isDimmed ? 0.55 : 1)
            .overlay(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.system(size: 13, weight: .semibold)).lineLimit(2).multilineTextAlignment(.leading)
                    if !caption.isEmpty { Text(verbatim: caption).font(.system(size: 11)).opacity(0.8).lineLimit(1) }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(EdgeInsets(top: 32, leading: 10, bottom: 9, trailing: 10))
                .background { LinearGradient(colors: [.clear, .black.opacity(0.88)], startPoint: .top, endPoint: .bottom) }
            }
            .overlay(alignment: .topLeading) { HStack(spacing: 4) { badges }.padding(7) }
            .frame(width: Covers.card.width, height: Covers.card.height)
            .background(palette.text.opacity(0.07))
            .clipShape(.rect(cornerRadius: 10))
            .overlay {
                // Only then, as each tooltip is a view of AppKit.
                if isOver {
                    RoundedRectangle(cornerRadius: 11).inset(by: -1).stroke(palette.accent, lineWidth: 2).contentShape(.rect)
                        .help(Text(verbatim: source.isEmpty ? title : title + "\n" + source))
                }
            }
            .contentShape(.rect)
            .onHover { isOver = $0 }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: title))
    }
}

struct Badge<Content: View>: View {
    enum Color { case accent, downloaded }

    let color: Color
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        content.font(.system(size: 12, weight: .heavy).monospacedDigit()).foregroundStyle(color == .accent ? palette.onAccent : .white)
            .padding(.horizontal, 7).frame(minHeight: 17)
            .background(color == .accent ? palette.accent : SwiftUI.Color(red: 0x2e / 255, green: 0x8a / 255, blue: 0x6e / 255), in: .rect(cornerRadius: 6))
    }
}

/// A result of a source: tells whether it is in the library, and adds it.
struct ResultCard: View {
    let model: AppModel
    let manga: SourceManga
    var caption = ""
    @State private var isAdding = false
    @State private var isOverStar = false

    var body: some View {
        let isInLibrary = model.library.ids.contains(manga.id)
        Button { model.open(.manga(manga.link)) } label: {
            Card(title: manga.title, caption: caption, cover: manga.cover, api: model.server.api, isDimmed: isInLibrary) {
                if isInLibrary { Badge(color: .accent) { Label("In library", systemImage: "star.fill").labelStyle(.iconOnly).font(.system(size: 10)) } }
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            if !isInLibrary {
                Button("Add to library", systemImage: isOverStar ? "star.fill" : "star", action: add).labelStyle(.iconOnly).buttonStyle(.plain)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(isOverStar ? Color(red: 0xf5 / 255, green: 0xc2 / 255, blue: 0x11 / 255) : .white)
                    .frame(width: 30, height: 30).background(.black.opacity(isOverStar ? 0.75 : 0.6), in: .circle).contentShape(.circle)
                    .onHover { isOverStar = $0 }
                    .padding(6).help("Add to library").disabled(isAdding)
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
