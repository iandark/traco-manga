import SwiftUI

/// A manga in each of the trackers connected.
struct MangaTracking: View {
    let api: API
    let manga: MangaLink
    @State private var trackers: [Tracker]?
    @State private var records: [TrackRecord] = []
    @State private var linking: Tracker?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Dialog(title: Text("Tracking"), width: 480, height: 480) {
            FailureText(failure: failure)
            if let trackers {
                if trackers.isEmpty {
                    StatusPage("No service connected", icon: "arrow.triangle.2.circlepath", "Connect AniList, MyAnimeList or another service in Settings → Tracking.")
                } else {
                    ScrollView {
                        VStack(spacing: 24) { ForEach(trackers) { tracker in BoxGroup(Text(verbatim: tracker.name)) { content(tracker) } } }
                    }
                }
            } else if failure == nil { LoadingPage() }
        }
        .task { await load() }
        .sheet(item: $linking) { tracker in
            LinkManga(api: api, tracker: tracker, text: manga.title) { result in change { try await api.bind(manga.id, to: result.remoteId, in: tracker.id) } }
        }
    }

    @ViewBuilder private func content(_ tracker: Tracker) -> some View {
        if let record = records.first(where: { $0.trackerId == tracker.id }) {
            Row(Text(verbatim: record.title)) {
                if let page = record.webPage {
                    Link(destination: page) { Label("Open on the site", systemImage: "safari") }.labelStyle(.iconOnly).buttonStyle(FlatButton(isRound: true)).help("Open on the site")
                }
                IconButton("Unlink", "trash", isRound: true) { change { try await api.unbind(record.id) } }
            }
            PickerRow("Status", value: Binding { record.status } set: { status in change { try await api.change(record.id, .status(status)) } }) {
                ForEach(tracker.statuses, id: \.value) { Text(verbatim: Self.name($0.name)).tag($0.value) }
            }
            ChaptersRead(record: record) { count in change { try await api.change(record.id, .chapter(count)) } }.id(record.lastChapterRead)
            PickerRow("Score", value: Binding { record.displayScore } set: { score in change { try await api.change(record.id, .score(score)) } }) {
                // Without a score, some services say it in a way of their own.
                if !tracker.scores.contains(record.displayScore) { Text(verbatim: record.displayScore).tag(record.displayScore) }
                ForEach(tracker.scores, id: \.self) { Text(verbatim: $0) }
            }
        } else {
            ActionRow("Not linked", "Find the title on the service to sync your progress", icon: "magnifyingglass") { linking = tracker }
        }
    }

    /// The services send them in English.
    static func name(_ status: String) -> String {
        switch status.lowercased() {
        case "reading": String(localized: "Reading")
        case "completed": String(localized: "Completed")
        case "on hold", "paused": String(localized: "Paused")
        case "dropped": String(localized: "Dropped")
        case "plan to read", "planning", "want to read": String(localized: "Plan to read")
        case "rereading", "repeating": String(localized: "Rereading")
        default: status
        }
    }

    private func change(_ request: @escaping () async throws -> Void) {
        Task {
            failure = nil
            do { try await request() } catch { failure = error.localizedDescription }
            await load()
        }
    }

    private func load() async {
        do {
            async let all = api.trackers()
            async let found = api.trackRecords(ofManga: manga.id)
            (trackers, records) = try await (all.filter(\.isLoggedIn), found)
        } catch { failure = error.localizedDescription }
    }
}

/// Saved once it stops changing, and not at each step.
private struct ChaptersRead: View {
    let record: TrackRecord
    let save: (Double) -> Void
    @State private var count = 0.0

    var body: some View {
        Row(Text("Chapters read"), record.totalChapters > 0 ? Text("of \(record.totalChapters)") : nil) {
            TextField("Chapters read", value: $count, format: .number).labelsHidden().multilineTextAlignment(.trailing).frame(width: 70)
            Stepper("Chapters read", value: $count, in: 0...(record.totalChapters > 0 ? Double(record.totalChapters) : 100_000)).labelsHidden()
        }
        .onAppear { count = record.lastChapterRead }
        .task(id: count) {
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled, count != record.lastChapterRead { save(count) }
        }
    }
}

private struct LinkManga: View {
    let api: API
    let tracker: Tracker
    @State var text: String
    let link: (TrackResult) -> Void
    @State private var searched = ""
    @State private var results: [TrackResult]?
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Dialog(title: Text("Link on \(tracker.name)"), width: 480, height: 480) {
            SearchField(prompt: "Search", text: $text) { searched = text }
            FailureText(failure: failure)
            if let results {
                if results.isEmpty { StatusPage("Nothing found", icon: "magnifyingglass") } else {
                    ScrollView {
                        Box {
                            ForEach(results) { result in
                                MangaRow(title: result.title, subtitle: subtitle(result), cover: result.coverUrl ?? "", api: result.coverUrl == nil ? nil : api) {
                                    link(result)
                                    dismiss()
                                } trailing: {}
                            }
                        }
                    }
                }
            } else if failure == nil { LoadingPage() }
        }
        .onAppear { searched = text }
        // A new search cancels the one before.
        .task(id: searched) {
            let words = searched.trimmingCharacters(in: .whitespaces)
            if words.isEmpty { return }
            (results, failure) = (nil, nil)
            do { results = try await api.search(tracker.id, words) } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func subtitle(_ result: TrackResult) -> String {
        ([result.publishingType, result.startDate].compactMap { $0 }.filter { !$0.isEmpty }
            + (result.totalChapters > 0 ? [String(localized: "\(result.totalChapters) chapters")] : [])).joined(separator: " · ")
    }
}

/// The trackers, in the settings.
struct TrackingSettings: View {
    let api: API
    let notices: Notices
    @State private var trackers: [Tracker]?
    @State private var connecting: Tracker?
    @State private var failure: String?

    var body: some View {
        BoxGroup("Tracking", "Syncs your reading progress with external services. Link each manga from its own page.") {
            ForEach(trackers ?? []) { tracker in
                HStack(spacing: 12) {
                    IconView(path: tracker.icon, api: api)
                    RowText(title: Text(verbatim: tracker.name), details: Text(tracker.isLoggedIn ? "Connected" : "Not connected"))
                    if tracker.isLoggedIn {
                        Button("Log out") { logOut(tracker) }.buttonStyle(PillButton(isSmall: true))
                    } else {
                        Button("Log in") { connecting = tracker }.buttonStyle(PillButton(kind: .main, isSmall: true))
                    }
                }
                .modifier(RowSpace())
            }
            if trackers == nil, failure == nil { ProgressView().controlSize(.small).modifier(RowSpace()) }
            if failure != nil { FailureText(failure: failure).modifier(RowSpace()) }
        }
        .task { await load() }
        .sheet(item: $connecting) { tracker in
            LogIn(api: api, tracker: tracker) {
                notices.show(String(localized: "Connected to \(tracker.name)"))
                Task { await load() }
            }
        }
    }

    private func logOut(_ tracker: Tracker) {
        Task {
            failure = nil
            do { try await api.logOut(of: tracker.id) } catch { failure = error.localizedDescription }
            await load()
        }
    }

    private func load() async {
        do { trackers = try await api.trackers() } catch { failure = error.localizedDescription }
    }
}

/// In the browser, or with a user and a password.
private struct LogIn: View {
    let api: API
    let tracker: Tracker
    let done: () -> Void
    @State private var user = ""
    @State private var password = ""
    @State private var failure: String?
    @State private var isSending = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Dialog(title: Text("Log in to \(tracker.name)"), width: 380) {
            if tracker.authUrl != nil {
                Text("Authorize access on the page that opened in your browser. This window closes by itself when you are done.")
                    .fixedSize(horizontal: false, vertical: true)
                if failure == nil { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
            } else {
                Box {
                    FieldRow(name: "Username or email", text: $user)
                    FieldRow(name: "Password", text: $password, isSecret: true)
                }
            }
            FailureText(failure: failure)
            if tracker.authUrl == nil {
                Button("Log in") { send { try await api.logIn(to: tracker.id, user: user, password: password) } }
                    .buttonStyle(PillButton(kind: .main, fills: true)).keyboardShortcut(.defaultAction).disabled(isSending || user.isEmpty || password.isEmpty)
            }
        }
        .task { if let page = tracker.authUrl { await logIn(page) } }
    }

    private func logIn(_ page: String) async {
        do {
            let callback = try await LoginCallback()
            guard let url = callback.page(page), NSWorkspace.shared.open(url) else {
                throw APIError(message: String(localized: "Could not open the browser"))
            }
            if let answer = try await callback.wait() { send { try await api.logIn(to: tracker.id, callback: answer) } }
        } catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }

    /// Once sent it counts, also if this is closed meanwhile.
    private func send(_ request: @escaping () async throws -> Void) {
        (isSending, failure) = (true, nil)
        Task {
            do {
                try await request()
                done()
                dismiss()
            } catch { failure = error.localizedDescription }
            isSending = false
        }
    }
}
