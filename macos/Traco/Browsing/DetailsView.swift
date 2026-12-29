import SwiftUI

struct DetailsView: View {
    let model: AppModel
    @Bindable var details: DetailsModel
    @State private var isExpanded = false
    @State private var choosesCategories = false
    @State private var showsTracking = false

    var body: some View {
        LoadedView(loader: details, load: { await details.load() }) {
            if let manga = details.manga {
                GeometryReader { area in
                    if area.size.width >= 700 {
                        HStack(spacing: 0) {
                            ScrollView { info(manga).padding() }.frame(width: 280)
                            Divider()
                            chapters(manga) { EmptyView() }
                        }
                    } else {
                        chapters(manga) { info(manga).padding(.vertical, 8) }
                    }
                }
            }
        }
        .toolbar {
            Button("Refresh from source", systemImage: "arrow.clockwise", action: model.refresh)
                .help("Refresh from source  (⌘R)").disabled(details.isRefreshing)
            if let page = details.manga?.webPage { Link(destination: page) { Label("Open in browser", systemImage: "safari") }.help("Open in browser") }
            Button("Tracking", systemImage: "arrow.triangle.2.circlepath") { showsTracking = true }.help("Tracking").disabled(details.manga == nil)
            Menu("Download chapters", systemImage: "arrow.down.circle") {
                Button("Next chapter") { Task { await details.downloadUnread(1) } }
                Button("Next 5") { Task { await details.downloadUnread(5) } }
                Button("Next 10") { Task { await details.downloadUnread(10) } }
                Button("All unread") { Task { await details.downloadUnread() } }
            }
            .help("Download chapters")
            Toggle("Unread only", systemImage: "line.3.horizontal.decrease", isOn: $details.showsOnlyUnread).help("Unread only")
            Button { details.isNewestFirst.toggle() } label: {
                Label(details.isNewestFirst ? "Newest first" : "Oldest first", systemImage: details.isNewestFirst ? "arrow.down" : "arrow.up")
            }
            .help(details.isNewestFirst ? "Newest first" : "Oldest first")
        }
        .sheet(isPresented: $showsTracking) {
            if let api = model.server.api { MangaTracking(api: api, manga: details.link) }
        }
        .sheet(isPresented: $choosesCategories) {
            if let api = model.server.api { ChooseCategories(api: api, manga: details.link.id) { await model.library.load() } }
        }
    }

    private func info(_ manga: Manga) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            CoverView(path: manga.cover, api: model.server.api).frame(maxWidth: 240)
            Text(verbatim: manga.title).font(.title2.bold()).textSelection(.enabled)
            let authors = [manga.author, manga.artist].compactMap { $0 }.filter { !$0.isEmpty }
            if !authors.isEmpty { Text(verbatim: Array(NSOrderedSet(array: authors)).map { "\($0)" }.joined(separator: ", ")).foregroundStyle(.secondary) }
            HStack(spacing: 4) {
                Text(Self.status(manga.status))
                if !manga.sourceName.isEmpty { Text(verbatim: "· \(manga.sourceName)") }
            }
            .font(.callout).foregroundStyle(.secondary)

            Button { if let next = details.next { read(manga, next) } } label: { readLabel.lineLimit(1).frame(maxWidth: .infinity) }
                .prominent().controlSize(.large).disabled(details.next == nil)
            Button { Task { choosesCategories = await details.toggleLibrary() } } label: {
                Label(manga.inLibrary ? "In library" : "Add to library", systemImage: manga.inLibrary ? "star.fill" : "star").frame(maxWidth: .infinity)
            }
            Button { choosesCategories = true } label: { Label("Categories", systemImage: "folder").frame(maxWidth: .infinity) }
                .disabled(!manga.inLibrary)

            if !manga.genres.isEmpty { Text(verbatim: manga.genres.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary) }
            if let text = manga.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                Text(verbatim: text).lineLimit(isExpanded ? nil : 6).textSelection(.enabled)
                Button(isExpanded ? "Show less" : "Show more") { isExpanded.toggle() }.buttonStyle(.link)
            }
        }
        .frame(maxWidth: 480, alignment: .leading)
    }

    private var readLabel: Text {
        guard let next = details.next else { return Text("No chapters") }
        let chapter = details.chapters[next]
        if chapter.isRead { return Text("Read again") }
        return next == 0 && chapter.lastPageRead == 0 ? Text("Start reading") : Text("Continue · \(chapter.name)")
    }

    private func chapters(_ manga: Manga, @ViewBuilder top: () -> some View) -> some View {
        List {
            top()
            Section {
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
                }
            } header: {
                let unread = details.chapters.count { !$0.isRead }
                HStack {
                    Text("\(details.chapters.count) chapters")
                    if unread > 0 { Text("\(unread) unread") }
                }
            }
        }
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

    var body: some View {
        HStack {
            Button(action: read) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: chapter.name).lineLimit(1)
                        if !subtitle.isEmpty { Text(verbatim: subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    Spacer()
                    if chapter.isBookmarked { Image(systemName: "bookmark.fill").foregroundStyle(.tint).help("Bookmarked").accessibilityLabel("Bookmarked") }
                    if chapter.isDownloaded { Image(systemName: "arrow.down.circle").foregroundStyle(.secondary).help("Downloaded").accessibilityLabel("Downloaded") }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            Button(chapter.isRead ? "Mark as unread" : "Mark as read", systemImage: chapter.isRead ? "checkmark.circle.fill" : "checkmark.circle",
                   action: toggleRead)
                .labelStyle(.iconOnly).buttonStyle(.borderless).help(chapter.isRead ? "Mark as unread" : "Mark as read")
        }
        .opacity(chapter.isRead ? 0.55 : 1)
        .padding(.vertical, 2)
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
