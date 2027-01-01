import SwiftUI

struct DetailsView: View {
    let model: AppModel
    @Bindable var details: DetailsModel
    @State private var isExpanded = false
    @State private var choosesCategories = false
    @State private var showsTracking = false
    @Environment(\.palette) private var palette

    var body: some View {
        Page(model, Text(verbatim: details.manga?.title ?? details.link.title), details.manga.map { Text(verbatim: $0.sourceName) }) {
            if let page = details.manga?.webPage {
                Link(destination: page) { Label("Open in browser", systemImage: "safari") }.labelStyle(.iconOnly).buttonStyle(FlatButton()).help("Open in browser")
            }
            IconButton("Refresh from source", "arrow.clockwise", help: "Refresh from source  (⌘R)", action: model.refresh)
                .disabled(details.isRefreshing || details.manga == nil)
        } content: {
            ServerGate(model.server) {
                LoadedView(loader: details, load: { await details.load() }) {
                    if let manga = details.manga {
                        GeometryReader { area in
                            if area.size.width >= 700 {
                                let width = min(max(328, area.size.width / 2), 560)
                                HStack(spacing: 0) {
                                    ScrollView { info(manga).padding(24) }.frame(width: width).background(palette.text.opacity(0.025))
                                    Rectangle().fill(palette.line).frame(width: 1)
                                    VStack(spacing: 0) {
                                        chaptersHeader
                                        chapters(manga) { EmptyView() }
                                    }
                                }
                            } else {
                                chapters(manga) {
                                    VStack(spacing: 0) {
                                        info(manga).padding(24)
                                        chaptersHeader
                                    }
                                    .bareRow()
                                }
                            }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showsTracking) {
            if let api = model.server.api { MangaTracking(api: api, manga: details.link) }
        }
        .sheet(isPresented: $choosesCategories) {
            if let api = model.server.api { ChooseCategories(api: api, manga: details.link.id) { await model.library.load() } }
        }
    }

    private func info(_ manga: Manga) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            CoverView(path: manga.cover, api: model.server.api, size: Covers.details)
                .background(palette.text.opacity(0.07))
                .clipShape(.rect(cornerRadius: 12))
                .shadow(color: .black.opacity(0.45), radius: 15, y: 10)
                .frame(maxWidth: .infinity)
                .padding(.bottom, 6)
            Text(verbatim: manga.title).font(.heading).textSelection(.enabled)
            let authors = [manga.author, manga.artist].compactMap { $0 }.filter { !$0.isEmpty }
            if !authors.isEmpty {
                Text(verbatim: Array(NSOrderedSet(array: authors)).map { "\($0)" }.joined(separator: " · ")).fontWeight(.semibold).foregroundStyle(palette.accentText)
                    .textSelection(.enabled)
            }
            HStack(spacing: 4) {
                Text(Self.status(manga.status))
                if !manga.sourceName.isEmpty { Text(verbatim: "· \(manga.sourceName)") }
            }
            .font(.small).foregroundStyle(.secondary)

            VStack(spacing: 8) {
                Button { if let next = details.next { read(manga, next) } } label: { readLabel }
                    .buttonStyle(PillButton(kind: .main, fills: true)).disabled(details.next == nil)
                Button { Task { choosesCategories = await details.toggleLibrary() } } label: {
                    Label(manga.inLibrary ? "In library" : "Add to library", systemImage: manga.inLibrary ? "star.fill" : "star")
                }
                .buttonStyle(PillButton(kind: manga.inLibrary ? .chosen : .plain, fills: true)).disabled(details.isChangingLibrary)
                HStack(spacing: 8) {
                    Button("Categories", systemImage: "list.bullet") { choosesCategories = true }.disabled(!manga.inLibrary)
                    Button("Tracking", systemImage: "arrow.triangle.2.circlepath") { showsTracking = true }
                }
                .buttonStyle(PillButton(isSmall: true, fills: true))
            }

            if !manga.genres.isEmpty {
                Flow {
                    ForEach(manga.genres, id: \.self) {
                        Text(verbatim: $0).font(.small).lineLimit(1).padding(.horizontal, 14).padding(.vertical, 3).background(palette.text.opacity(0.09), in: .capsule)
                    }
                }
            }
            if let text = manga.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Text(verbatim: text).lineSpacing(5).opacity(0.88).lineLimit(isExpanded ? nil : 6).textSelection(.enabled)
                Button(isExpanded ? "Show less" : "Show more") { isExpanded.toggle() }.buttonStyle(.plain).fontWeight(.bold).foregroundStyle(palette.accentText)
            }
        }
    }

    private var readLabel: Text {
        guard let next = details.next else { return Text("No chapters") }
        let chapter = details.chapters[next]
        if chapter.isRead { return Text("Read again") }
        return next == 0 && chapter.lastPageRead == 0 ? Text("Start reading") : Text("Continue · \(chapter.name)")
    }

    private var chaptersHeader: some View {
        HStack(spacing: 6) {
            let unread = details.chapters.count { !$0.isRead }
            HStack(spacing: 0) {
                Text("\(details.chapters.count) chapters")
                if unread > 0 { Text(verbatim: " · ") + Text("\(unread) unread") }
            }
            .font(.subtitle).lineLimit(1).accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            Spacer()
            Menu("Download chapters", systemImage: "arrow.down.to.line") {
                Button("Next chapter") { Task { await details.downloadUnread(1) } }
                Button("Next 5") { Task { await details.downloadUnread(5) } }
                Button("Next 10") { Task { await details.downloadUnread(10) } }
                Button("All unread") { Task { await details.downloadUnread() } }
            }
            .labelStyle(.iconOnly).menuStyle(.button).menuIndicator(.hidden).buttonStyle(FlatButton()).fixedSize().help("Download chapters")
            IconButton("Unread only", "eye.slash", isOn: details.showsOnlyUnread) { details.showsOnlyUnread.toggle() }
                .accessibilityAddTraits(details.showsOnlyUnread ? .isSelected : [])
            IconButton(details.isNewestFirst ? "Newest first" : "Oldest first", "line.3.horizontal.decrease") { details.isNewestFirst.toggle() }
                // The lines grow with the oldest at the top.
                .scaleEffect(y: details.isNewestFirst ? 1 : -1)
        }
        .padding(EdgeInsets(top: 14, leading: 20, bottom: 8, trailing: 14))
    }

    private func chapters(_ manga: Manga, @ViewBuilder top: () -> some View) -> some View {
        List {
            top()
            ForEach(details.shown) { chapter in
                ChapterRow(chapter: chapter) { read(manga, details.chapters.firstIndex { $0.id == chapter.id }) } toggleRead: {
                    Task { await details.setRead([chapter.id], !chapter.isRead) }
                }
                .contextMenu {
                    Button(chapter.isRead ? "Mark as unread" : "Mark as read") { Task { await details.setRead([chapter.id], !chapter.isRead) } }
                    Button("Mark previous as read") { Task { await details.setRead(details.unreadBefore(chapter), true) } }
                    Divider()
                    if chapter.isDownloaded {
                        Button("Delete download") { Task { await details.deleteDownload(chapter.id) } }
                    } else {
                        Button("Download") { Task { await details.download([chapter.id]) } }
                    }
                }
                .bareRow()
            }
        }
        .bare()
    }

    private func read(_ manga: Manga, _ index: Int?) {
        if let index { model.read(manga, details.chapters, at: index) }
    }

    private static func status(_ status: String) -> LocalizedStringKey {
        switch status {
        case "ONGOING": "Ongoing"
        case "COMPLETED": "Completed"
        case "LICENSED": "Licensed"
        case "PUBLISHING_FINISHED": "Publishing finished"
        case "CANCELLED": "Cancelled"
        case "ON_HIATUS": "On hiatus"
        default: "Unknown status"
        }
    }
}

private struct ChapterRow: View {
    let chapter: Chapter
    let read: () -> Void
    let toggleRead: () -> Void

    @State private var isOver = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            Button(action: read) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: chapter.name).fontWeight(.semibold).lineLimit(1)
                        if !subtitle.isEmpty { Text(verbatim: subtitle).font(.small).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    .opacity(chapter.isRead ? 0.45 : 1)
                    Spacer(minLength: 0)
                    if chapter.isBookmarked { Image(systemName: "bookmark.fill").foregroundStyle(palette.accentText).help("Bookmarked").accessibilityLabel("Bookmarked") }
                    if chapter.isDownloaded { Image(systemName: "arrow.down.to.line").foregroundStyle(.secondary).help("Downloaded").accessibilityLabel("Downloaded") }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            IconButton(chapter.isRead ? "Mark as unread" : "Mark as read", "checkmark", isRound: true, action: toggleRead)
                // Not hidden: VoiceOver would not find it.
                .foregroundStyle(chapter.isRead ? palette.accentText : isOver ? palette.text : .clear)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 54)
        .background(palette.text.opacity(isOver ? 0.05 : 0), in: .rect(cornerRadius: 8))
        .onHover { isOver = $0 }
    }

    private var subtitle: String {
        [chapter.uploaded.map(relativeDay), chapter.scanlator.flatMap { $0.isEmpty ? nil : $0 },
         !chapter.isRead && chapter.lastPageRead > 0 ? String(localized: "Page \(chapter.lastPageRead + 1)") : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// "Today", "Yesterday", "3 days ago" within the last week, in the words of the system; after that, the date.
func relativeDay(_ date: Date) -> String {
    let calendar = Calendar.current
    let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: .now)).day ?? 0
    guard (0...6).contains(days) else { return date.formatted(date: .numeric, time: .omitted) }
    let formatter = RelativeDateTimeFormatter()
    formatter.dateTimeStyle = .named
    formatter.formattingContext = .beginningOfSentence
    return formatter.localizedString(from: DateComponents(day: -days))
}
