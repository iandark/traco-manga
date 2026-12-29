import SwiftUI

struct HistoryView: View {
    let model: AppModel
    @Bindable var history: HistoryModel
    @State private var asksToClear = false

    var body: some View {
        LoadedView(loader: history, load: history.load) {
            if history.entries.isEmpty {
                ContentUnavailableView("No history", systemImage: "clock", description: Text("Chapters you open appear here."))
            } else {
                List {
                    ForEach(history.days, id: \.day) { day in
                        Section { ForEach(day.entries, content: row) } header: { Text(verbatim: relativeDay(day.day)) }
                    }
                }
                .scrollPosition(id: $history.scrolled)
            }
        }
        .toolbar {
            Button("Reload", systemImage: "arrow.clockwise", action: model.refresh).help("Reload  (⌘R)")
            Button("Clear history", systemImage: "trash") { asksToClear = true }.help("Clear history").disabled(history.entries.isEmpty)
        }
        .confirmationDialog("Clear history?", isPresented: $asksToClear) {
            Button("Clear", role: .destructive, action: history.removeAll)
        } message: {
            Text("Your reading progress is kept; only the history list is cleared.")
        }
    }

    private func row(_ entry: HistoryEntry) -> some View {
        HStack {
            Button { model.read(entry) } label: {
                HStack {
                    CoverView(path: entry.manga.cover, api: model.server.api).frame(width: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: entry.manga.title).lineLimit(1)
                        Text(verbatim: subtitle(entry)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Continue reading")
            Button("Open manga", systemImage: "info.circle") { open(entry) }.labelStyle(.iconOnly).buttonStyle(.borderless).help("Open manga")
            Button("Remove from history", systemImage: "trash") { history.remove(entry) }.labelStyle(.iconOnly).buttonStyle(.borderless)
                .help("Remove from history")
        }
        .contextMenu {
            Button("Open manga") { open(entry) }
            Button("Remove from history") { history.remove(entry) }
        }
    }

    private func open(_ entry: HistoryEntry) { model.historyPath.append(MangaLink(id: entry.manga.id, title: entry.manga.title)) }

    private func subtitle(_ entry: HistoryEntry) -> String {
        let time = Date(timeIntervalSince1970: Double(entry.readAt)).formatted(date: .omitted, time: .shortened)
        let page = !entry.chapter.isRead && entry.chapter.lastPageRead > 0 ? [String(localized: "page \(entry.chapter.lastPageRead + 1)")] : []
        return ([entry.chapter.name, time] + page).joined(separator: " · ")
    }
}
