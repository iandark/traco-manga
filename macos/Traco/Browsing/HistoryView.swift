import SwiftUI

struct HistoryView: View {
    let model: AppModel
    @Bindable var history: HistoryModel
    @State private var asksToClear = false

    var body: some View {
        Page(model, Text("History")) {
            IconButton("Clear history", "trash") { asksToClear = true }.disabled(history.entries.isEmpty)
        } content: {
            ServerGate(model.server) {
                LoadedView(loader: history, load: history.load) {
                    if history.entries.isEmpty { StatusPage("No history", icon: "clock", "Chapters you open appear here.") } else {
                        DayList(days: history.days, scrolled: $history.scrolled, row: row)
                    }
                }
            }
        }
        .confirmationDialog("Clear history?", isPresented: $asksToClear) {
            Button("Clear", role: .destructive, action: history.removeAll)
        } message: {
            Text("Your reading progress is kept; only the history list is cleared.")
        }
    }

    private func row(_ entry: HistoryEntry) -> some View {
        MangaRow(title: entry.manga.title, subtitle: subtitle(entry), cover: entry.manga.cover, api: model.server.api, isRead: entry.chapter.isRead) {
            open(entry)
        } action: {
            model.read(entry.chapter, of: entry.manga)
        } trailing: {
            IconButton("Remove from history", "trash", isRound: true) { history.remove(entry) }
        }
        .help("Continue reading")
        .contextMenu {
            Button("Open manga") { open(entry) }
            Button("Remove from history") { history.remove(entry) }
        }
    }

    private func open(_ entry: HistoryEntry) { model.open(.manga(entry.manga.link)) }

    private func subtitle(_ entry: HistoryEntry) -> String {
        let time = Date(timeIntervalSince1970: Double(entry.readAt)).formatted(date: .omitted, time: .shortened)
        let page = !entry.chapter.isRead && entry.chapter.lastPageRead > 0 ? [String(localized: "page \(entry.chapter.lastPageRead + 1)")] : []
        return ([entry.chapter.name, time] + page).joined(separator: " · ")
    }
}

/// Entries by day, each day in a box.
struct DayList<Entry: Identifiable<Int>, Row: View>: View {
    let days: [(day: Date, entries: [Entry])]
    @Binding var scrolled: Int?
    let row: (Entry) -> Row

    var body: some View {
        List {
            ForEach(days, id: \.day) { day in
                ForEach(day.entries) { entry in
                    let isFirst = entry.id == day.entries.first?.id
                    VStack(alignment: .leading, spacing: 8) {
                        // With the first row, so that every row of the list is an entry.
                        if isFirst { Text(verbatim: relativeDay(day.day)).font(.strong).accessibilityAddTraits(.isHeader).padding(.top, 14) }
                        row(entry).boxed(isFirst: isFirst, isLast: entry.id == day.entries.last?.id)
                    }
                    .clamped(900)
                    .bareRow()
                }
            }
        }
        .bare()
        .scrollPosition(id: $scrolled)
    }
}

/// A cover, that opens the manga, with what is said of it.
struct MangaRow<Trailing: View>: View {
    let title: String
    let subtitle: String
    let cover: String
    let api: API?
    var isRead = false
    var openManga: (() -> Void)?
    let action: () -> Void
    @ViewBuilder let trailing: Trailing
    @State private var isOver = false
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 12) {
            if let openManga {
                Button(action: openManga) { Thumb(path: cover, api: api) }.buttonStyle(.plain).help("Open manga").accessibilityLabel("Open manga")
            } else { Thumb(path: cover, api: api) }
            Button(action: action) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.strong).lineLimit(1)
                    Text(verbatim: subtitle).font(.small).foregroundStyle(.secondary).lineLimit(1)
                }
                .opacity(isRead ? 0.5 : 1)
                .frame(maxWidth: .infinity, minHeight: 60, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            trailing
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(palette.text.opacity(isOver ? 0.04 : 0))
        .onHover { isOver = $0 }
    }
}
