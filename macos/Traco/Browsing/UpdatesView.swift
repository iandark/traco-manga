import SwiftUI

/// The new chapters of the library, by day.
struct UpdatesView: View {
    let model: AppModel
    @Bindable var updates: UpdatesModel

    var body: some View {
        Page(model, Text("Updates")) {
            IconButton("Check for new chapters", "arrow.clockwise", help: "Check for new chapters  (⌘R)", action: model.refresh)
                .disabled(updates.isUpdating || isLibraryEmpty || model.server.api == nil)
        } content: {
            ServerGate(model.server) {
                VStack(spacing: 0) {
                    if let jobs = updates.jobs {
                        HStack(spacing: 12) {
                            Text("Updating \(jobs.finishedJobs) of \(jobs.totalJobs)").font(.small)
                            ProgressView(value: Double(jobs.finishedJobs), total: Double(max(1, jobs.totalJobs, jobs.finishedJobs)))
                        }
                        .padding(.horizontal, 16).padding(.bottom, 8)
                    }
                    LoadedView(loader: updates, load: updates.load) {
                        if !updates.entries.isEmpty { list } else if isLibraryEmpty {
                            StatusPage("Your library is empty", icon: "arrow.triangle.2.circlepath",
                                       "New chapters of the manga in your library appear here. Use Browse to add manga.")
                        } else {
                            StatusPage("No new chapters", icon: "arrow.triangle.2.circlepath",
                                       "Use the refresh button to check for new chapters of the manga in your library.")
                        }
                    }
                }
                .task { if case .never = model.library.loading { await model.library.load() } }
            }
        }
    }

    private var isLibraryEmpty: Bool { if case .loaded = model.library.loading { model.library.content.mangas.isEmpty } else { false } }

    private var list: some View {
        DayList(days: updates.days, scrolled: $updates.scrolled, row: row)
    }

    private func row(_ entry: UpdateEntry) -> some View {
        MangaRow(title: entry.manga.title, subtitle: subtitle(entry), cover: entry.manga.cover, api: model.server.api, isRead: entry.chapter.isRead) {
            model.open(.manga(entry.manga.link))
        } action: {
            model.read(entry.chapter, of: entry.manga)
        } trailing: {
            if entry.chapter.isDownloaded {
                Image(systemName: "arrow.down.to.line").foregroundStyle(.secondary).frame(width: 34).help("Downloaded").accessibilityLabel("Downloaded")
            } else {
                IconButton("Download", "arrow.down.to.line", isRound: true) { Task { await updates.download(entry) } }.disabled(updates.queued.contains(entry.id))
            }
        }
        .contextMenu {
            Button("Open manga") { model.open(.manga(entry.manga.link)) }
            if !entry.chapter.isDownloaded { Button("Download") { Task { await updates.download(entry) } } }
        }
    }

    private func subtitle(_ entry: UpdateEntry) -> String {
        entry.chapter.name + " · " + Date(timeIntervalSince1970: Double(entry.fetchedAt)).formatted(date: .omitted, time: .shortened)
    }
}

/// The queue of downloads of the server.
struct DownloadsView: View {
    let model: AppModel
    let downloads: DownloadsModel

    @Environment(\.palette) private var palette

    var body: some View {
        let status = downloads.downloads
        let isRunning = status?.isRunning ?? false
        Page(model, Text("Downloads")) {
            IconButton(isRunning ? "Pause downloads" : "Resume downloads", isRunning ? "pause.fill" : "play.fill") {
                Task { await downloads.act { try await $0.setDownloading(!isRunning) } }
            }
            .disabled((status?.pendingCount ?? 0) == 0)
            IconButton("Clear queue", "trash") { Task { await downloads.act { try await $0.clearDownloads() } } }.disabled(status?.queue.isEmpty ?? true)
        } content: {
            ServerGate(model.server) {
                LoadedView(loader: downloads, load: downloads.watch) {
                    if let status, !status.queue.isEmpty { list(status) } else {
                        StatusPage("No downloads in the queue", icon: "arrow.down.to.line", "Download chapters from the manga page or from Updates to read offline.")
                    }
                }
            }
        }
    }

    private func list(_ status: Downloads) -> some View {
        List {
            Text(Self.summary(status)).font(.strong).accessibilityAddTraits(.isHeader).padding(EdgeInsets(top: 12, leading: 0, bottom: 10, trailing: 0))
                .frame(maxWidth: .infinity, alignment: .leading).clamped(900).bareRow()
            ForEach(status.queue) { item in
                row(item, status.isRunning).boxed(isFirst: item.id == status.queue.first?.id, isLast: item.id == status.queue.last?.id).clamped(900).bareRow()
            }
        }
        .bare()
    }

    static func summary(_ status: Downloads) -> LocalizedStringKey {
        let count = status.pendingCount
        if count == 0 { return "Queue finished" }
        return status.isRunning ? "Downloading \(count) chapters" : "\(count) chapters paused"
    }

    private func row(_ item: Downloads.Item, _ isRunning: Bool) -> some View {
        HStack(spacing: 12) {
            Thumb(path: item.manga.cover, api: model.server.api)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.manga.title).font(.strong).lineLimit(1)
                HStack {
                    Text(verbatim: item.chapter.name).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(verbatim: state(item, isRunning)).monospacedDigit().foregroundStyle(item.state == .error ? palette.red : palette.text)
                }
                .font(.small)
                ProgressView(value: item.progress.clamped(to: 0...1)).controlSize(.small)
            }
            IconButton("Remove from queue", "xmark", isRound: true) { Task { await downloads.act { try await $0.dequeueDownloads([item.id]) } } }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func state(_ item: Downloads.Item, _ isRunning: Bool) -> String {
        switch item.state {
        case .downloading: item.progress.clamped(to: 0...1).formatted(.percent.precision(.fractionLength(0)))
        case .queued: isRunning ? String(localized: "Queued") : String(localized: "Paused")
        case .finished: String(localized: "Finished")
        case .error: item.tries > 0 ? String(localized: "Error (\(item.tries) attempts)") : String(localized: "Error")
        }
    }
}
