import Foundation

@MainActor @Observable final class UpdatesModel: Loader {
    private(set) var entries: [UpdateEntry] = []
    /// While the library is being updated.
    private(set) var jobs: UpdateJobs?
    private(set) var isUpdating = false
    /// Asked to be downloaded since the list was loaded.
    private(set) var queued: Set<Int> = []
    var scrolled: Int?
    private let server: Server
    private let notices: Notices
    private let changed: () async -> Void
    @ObservationIgnored private var follow: UpdateFollow?
    @ObservationIgnored private var following: Task<Void, Never>?

    init(server: Server, notices: Notices, changed: @escaping () async -> Void) {
        self.server = server
        self.notices = notices
        self.changed = changed
    }

    var days: [(day: Date, entries: [UpdateEntry])] {
        Dictionary(grouping: entries) { Calendar.current.startOfDay(for: Date(timeIntervalSince1970: Double($0.fetchedAt))) }
            .sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    func load() async {
        guard let api = server.api else { return }
        await load({ try await api.updates() }) { (entries, queued) = ($0, []) }
    }

    func download(_ entry: UpdateEntry) async {
        guard let api = server.api, queued.insert(entry.id).inserted else { return }
        do {
            try await api.enqueueDownloads([entry.id])
            notices.show(String(localized: "Chapter queued for download"))
        } catch {
            queued.remove(entry.id)
            notices.show(String(localized: "Error: \(error.localizedDescription)"))
        }
    }

    /// Looks for new chapters of the library.
    func update() async {
        guard let api = server.api, !isUpdating else { return }
        isUpdating = true
        do {
            let isRunning = try await api.updateLibrary()
            // Already followed, as one that the server started by itself: that one takes it.
            watch()
            follow?.requested = isRunning
        } catch {
            isUpdating = following != nil
            notices.show(String(localized: "Error updating: \(error.localizedDescription)"))
        }
    }

    /// Follows an update to its end, also one that the server started by itself.
    func watch() {
        if following != nil { return }
        let follow = UpdateFollow()
        self.follow = follow
        following = Task {
            let (outcome, reloads) = await follow.run {
                guard let api = server.api else { throw ServerGone() }
                return try await api.updateJobs()
            } pause: {
                try? await Task.sleep(for: .seconds(1.5))
            } show: {
                (jobs, isUpdating) = ($0, true)
            }
            if Task.isCancelled { return }
            (jobs, isUpdating, following, self.follow) = (nil, false, nil, nil)
            if let text = outcome.text { notices.show(text) }
            if reloads { await changed() }
        }
    }

    func clear() {
        following?.cancel()
        (entries, queued, jobs, isUpdating, following, follow) = ([], [], nil, false, nil, nil)
        reset()
    }
}

/// Asks how an update goes until it ends. The rules are those of linux/src/updates.rs.
@MainActor final class UpdateFollow {
    enum Outcome: Equatable {
        /// None was running, and nobody asked for one.
        case idle
        case done
        /// The filters of the server left some manga out.
        case skipped(Int)
        case stopped(Int, of: Int)
        /// Asked for and never seen running: it ended between two questions, or did not start.
        case unconfirmed
        /// The server stopped answering. The update may go on.
        case lost(String)

        var text: String? {
            switch self {
            case .idle: nil
            case .done: String(localized: "Library updated")
            case .skipped(let count): String(localized: "\(count) manga skipped by the update filters (change them in Settings)")
            case .stopped(let finished, let total): String(localized: "The update stopped after \(finished) of \(total) manga")
            case .unconfirmed: String(localized: "The update ended before it could be followed, or did not start; the lists were reloaded")
            case .lost(let reason): String(localized: "Lost contact with the server during the update: \(reason)")
            }
        }
    }

    /// Set when the person asks for an update: whether the server said that it runs.
    var requested: Bool?
    private var wasRunning = false
    private var isAsked = false
    /// How many answers that none is running still mean that it did not start yet.
    private var patience = 0
    private var last: UpdateJobs?

    /// Returns also whether the lists have to load again. What a question made before a request says, an answer
    /// or a failure, is not about it: there is always one made after it.
    func run(_ ask: () async throws -> UpdateJobs, pause: () async -> Void, show: (UpdateJobs) -> Void) async -> (Outcome, reloads: Bool) {
        var failures = 0
        while true {
            if let isRunning = requested {
                requested = nil
                (isAsked, patience, failures) = (true, 3, 0)
                if isRunning { wasRunning = true }
            }
            let answer: Result<UpdateJobs, any Error>
            do { answer = .success(try await ask()) } catch { answer = .failure(error) }
            if requested != nil { continue }
            switch answer {
            case .success(let jobs):
                failures = 0
                last = jobs
                if jobs.isRunning {
                    wasRunning = true
                    show(jobs)
                } else if !wasRunning, patience > 0 { patience -= 1 } else { return (outcome, wasRunning || isAsked) }
            case .failure(let error):
                failures += 1
                if failures >= 5 || error is ServerGone || Task.isCancelled {
                    return (wasRunning || isAsked ? .lost(error.localizedDescription) : .idle, wasRunning || isAsked)
                }
            }
            await pause()
        }
    }

    private var outcome: Outcome {
        guard let last, wasRunning || isAsked else { return .idle }
        if wasRunning, last.finishedJobs < last.totalJobs { return .stopped(last.finishedJobs, of: last.totalJobs) }
        if last.skippedMangasCount > 0 { return .skipped(last.skippedMangasCount) }
        return wasRunning ? .done : .unconfirmed
    }
}

@MainActor @Observable final class DownloadsModel: Loader {
    private(set) var downloads: Downloads?
    private let server: Server
    private let notices: Notices
    /// Some ended, or left the queue.
    private let changed: () async -> Void
    @ObservationIgnored private var hasFailed = false

    init(server: Server, notices: Notices, changed: @escaping () async -> Void) {
        self.server = server
        self.notices = notices
        self.changed = changed
    }

    /// Asks each second, only while it is on the screen.
    func watch() async {
        while !Task.isCancelled {
            let failure = await load()
            if let failure, !hasFailed, downloads != nil { notices.show(String(localized: "Could not check the downloads: \(failure)")) }
            hasFailed = failure != nil
            try? await Task.sleep(for: .seconds(1))
        }
    }

    @discardableResult private func load() async -> String? {
        guard let api = server.api else { return nil }
        let before = downloads?.queue.count ?? 0
        let failure = await load({ try await api.downloads() }) { downloads = $0 }
        if let count = downloads?.queue.count, count < before { await changed() }
        return failure
    }

    func act(_ change: (API) async throws -> Void) async {
        guard let api = server.api else { return }
        do { try await change(api) } catch { notices.show(String(localized: "Error: \(error.localizedDescription)")) }
        await load()
    }

    func clear() {
        downloads = nil
        reset()
    }
}
