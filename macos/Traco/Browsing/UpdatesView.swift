import SwiftUI

/// The new chapters of the library, by day.
struct UpdatesView: View {
    let model: AppModel
    @Bindable var updates: UpdatesModel

    var body: some View {
        LoadedView(loader: updates, load: updates.load) {
            if !updates.entries.isEmpty { list } else if isLibraryEmpty {
                ContentUnavailableView("Your library is empty", systemImage: "books.vertical",
                                       description: Text("New chapters of the manga in your library appear here. Use Browse to add manga."))
            } else {
                ContentUnavailableView("No new chapters", systemImage: "bell",
                                       description: Text("Use the refresh button to check for new chapters of the manga in your library."))
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if let jobs = updates.jobs {
                ProgressView(value: Double(jobs.finishedJobs), total: Double(max(1, jobs.totalJobs, jobs.finishedJobs))) {
                    Text("Updating \(jobs.finishedJobs) of \(jobs.totalJobs)").font(.caption)
                }
                .bar()
            }
        }
        .toolbar {
            Button("Check for new chapters", systemImage: "arrow.clockwise", action: model.refresh)
                .help("Check for new chapters  (⌘R)").disabled(updates.isUpdating || isLibraryEmpty)
        }
        .task {
            if case .never = model.library.loading { await model.library.load() }
        }
    }

    private var isLibraryEmpty: Bool { if case .loaded = model.library.loading { model.library.content.mangas.isEmpty } else { false } }

    private var list: some View {
        List {
            ForEach(updates.days, id: \.day) { day in
                Section { ForEach(day.entries, content: row) } header: { Text(verbatim: relativeDay(day.day)) }
            }
        }
        .scrollPosition(id: $updates.scrolled)
    }

    private func row(_ entry: UpdateEntry) -> some View {
        HStack {
            Button { model.read(entry.chapter, of: entry.manga) } label: {
                MangaRow(title: entry.manga.title, subtitle: subtitle(entry), cover: entry.manga.cover, api: model.server.api)
            }
            .buttonStyle(.plain)
            .opacity(entry.chapter.isRead ? 0.55 : 1)
            Button("Open manga", systemImage: "info.circle") { model.open(.manga(entry.manga.link)) }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Open manga")
            if entry.chapter.isDownloaded {
                Image(systemName: "checkmark.circle").foregroundStyle(.secondary).help("Downloaded").accessibilityLabel("Downloaded")
            } else {
                Button("Download", systemImage: "arrow.down.circle") { Task { await updates.download(entry) } }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Download").disabled(updates.queued.contains(entry.id))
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

    var body: some View {
        LoadedView(loader: downloads, load: downloads.watch) {
            if let status = downloads.downloads, !status.queue.isEmpty {
                List {
                    Section { ForEach(status.queue) { row($0, status.isRunning) } } header: { Text(Self.summary(status)) }
                }
            } else {
                ContentUnavailableView("No downloads in the queue", systemImage: "arrow.down.circle",
                                       description: Text("Download chapters from the manga page or from Updates to read offline."))
            }
        }
        .toolbar {
            let status = downloads.downloads
            let isRunning = status?.isRunning ?? false
            Button(isRunning ? "Pause downloads" : "Resume downloads", systemImage: isRunning ? "pause" : "play") {
                Task { await downloads.act { try await $0.setDownloading(!isRunning) } }
            }
            .help(isRunning ? "Pause downloads" : "Resume downloads").disabled((status?.pendingCount ?? 0) == 0)
            Button("Clear queue", systemImage: "trash") { Task { await downloads.act { try await $0.clearDownloads() } } }
                .help("Clear queue").disabled(status?.queue.isEmpty ?? true)
        }
    }

    static func summary(_ status: Downloads) -> LocalizedStringKey {
        let count = status.pendingCount
        if count == 0 { return "Queue finished" }
        return status.isRunning ? "Downloading \(count) chapters" : "\(count) chapters paused"
    }

    private func row(_ item: Downloads.Item, _ isRunning: Bool) -> some View {
        HStack {
            CoverView(path: item.manga.cover, api: model.server.api).frame(width: 40)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.manga.title).lineLimit(1)
                HStack {
                    Text(verbatim: item.chapter.name).foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Text(verbatim: state(item, isRunning)).monospacedDigit().foregroundStyle(item.state == .error ? .red : .secondary)
                }
                .font(.caption)
                ProgressView(value: item.progress.clamped(to: 0...1)).controlSize(.small)
            }
            Button("Remove from queue", systemImage: "xmark") { Task { await downloads.act { try await $0.dequeueDownloads([item.id]) } } }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove from queue")
        }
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
