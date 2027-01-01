import Foundation

/// Creates and restores backups. The rules are those of linux/src/settings.rs.
@MainActor @Observable final class BackupModel {
    enum State {
        case idle
        /// Asking the server, or reading the file.
        case checking
        /// The previous restore may still be running: whether to go on.
        case unsure
        /// To be confirmed.
        case ready(Backup)
        /// What it is doing, and how much of it is done, if known.
        case restoring(String, Double?)
    }

    struct Backup {
        let name: String
        let file: Data
        let missingSources: [String]
        let missingTrackers: [String]
    }

    /// A restore whose end was not seen: the server is asked about it before another one starts.
    enum Unconfirmed: Equatable {
        case started(String)
        /// Sent without a valid answer: there is nothing to ask about.
        case sent
    }

    private(set) var state = State.idle
    private(set) var isCreating = false
    /// Chooses a file: nil if none was.
    var choose: () async -> URL? = { nil }
    /// By server: the number of a restore means nothing to another one.
    @ObservationIgnored private var unconfirmedIn: [String: Unconfirmed] = [:]
    var unconfirmed: Unconfirmed? { unconfirmedIn[server.key] }
    /// The number of the last restore sent to each server. The answer to one before it says nothing about it.
    @ObservationIgnored private var lastSentTo: [String: Int] = [:]
    @ObservationIgnored private var sent = 0
    /// Changes with the server. What was asked before is not about the one in use.
    @ObservationIgnored private var session = 0
    private let server: Server
    private let notices: Notices
    private let restored: () async -> Void
    private let interval: Duration

    init(server: Server, notices: Notices, interval: Duration = .milliseconds(800), restored: @escaping () async -> Void) {
        self.server = server
        self.notices = notices
        self.interval = interval
        self.restored = restored
    }

    var isBusy: Bool { if case .idle = state { false } else { true } }

    // MARK: Restoring

    func start() async {
        if isBusy { return }
        switch unconfirmed {
        case nil: await pick()
        case .sent: state = .unsure
        case .started(let id):
            state = .checking
            let mine = session, key = server.key
            do {
                let status = try await api.restoreStatus(id)?.state
                guard mine == session else { return }
                switch status {
                case nil, "SUCCESS", "FAILURE":
                    unconfirmedIn[key] = nil
                    await pick()
                default: await follow(id)
                }
            } catch { if mine == session { state = .unsure } }
        }
    }

    /// Over one not confirmed, which is still asked about if this one does not start.
    func startAnyway() async { await pick() }

    func cancel() { state = .idle }

    /// Another server takes the place of this one. A restore goes on there, without being followed: it is asked
    /// about if that server comes back.
    func clear() {
        session += 1
        if case .restoring = state { notices.show(stopped(String(localized: "another server is in use"))) }
        state = .idle
    }

    private func stopped(_ reason: String) -> String { String(localized: "Stopped following the restore: \(reason). Check the library later.") }

    private var api: API { get throws { if let api = server.api { api } else { throw ServerGone() } } }

    private func pick() async {
        state = .checking
        let mine = session, url = await choose()
        guard mine == session else { return }
        guard let url else { return state = .idle }
        do {
            let file = try await Self.read(url)
            guard mine == session else { return }
            let missing = try await api.validateBackup(url.lastPathComponent, file)
            guard mine == session else { return }
            state = .ready(Backup(name: url.lastPathComponent, file: file, missingSources: missing.sources, missingTrackers: missing.trackers))
        } catch { if mine == session { fail(error.localizedDescription) } }
    }

    // A backup may be large, or in a slow disk: not in the main actor.
    @concurrent private nonisolated static func read(_ url: URL) async throws -> Data { try Data(contentsOf: url) }
    @concurrent private nonisolated static func write(_ file: Data, to url: URL) async throws { try file.write(to: url, options: .atomic) }

    func restore(_ backup: Backup) async {
        state = .restoring(String(localized: "Uploading…"), nil)
        guard let api = server.api else { return fail(ServerGone().localizedDescription) }
        // Known from here on, also if the server changes before the answer.
        let mine = session, key = server.key, before = unconfirmed
        sent += 1
        let number = sent
        lastSentTo[key] = number
        unconfirmedIn[key] = .sent
        do throws(RestoreError) {
            let id = try await api.restoreBackup(backup.name, backup.file)
            if lastSentTo[key] == number { unconfirmedIn[key] = .started(id) }
            if mine == session { await follow(id) }
        } catch {
            if case .refused = error, lastSentTo[key] == number { unconfirmedIn[key] = before }
            if mine == session { fail(error.message) }
        }
    }

    /// Until it ends, or until the server stops answering or the restore stops advancing for too long.
    private func follow(_ id: String) async {
        state = .restoring(String(localized: "Restoring…"), nil)
        let mine = session
        var failures = 0, last: RestoreStatus?, changed = ContinuousClock.now
        func lose(_ reason: String) {
            unconfirmedIn[server.key] = .started(id)
            state = .idle
            notices.show(stopped(reason))
        }
        while true {
            try? await Task.sleep(for: interval)
            guard mine == session else { return }
            guard let api = server.api else { return lose(ServerGone().localizedDescription) }
            let status: RestoreStatus?
            do { status = try await api.restoreStatus(id) } catch {
                guard mine == session else { return }
                failures += 1
                if failures >= 15 { return lose(error.localizedDescription) }
                continue
            }
            guard mine == session else { return }
            failures = 0
            // The server started again, and it ended with it.
            guard let status else { return end(String(localized: "restore not found")) }
            if status != last { (last, changed) = (status, .now) } else if ContinuousClock.now > changed + .seconds(600) {
                return lose(String(localized: "Timed out"))
            }
            switch status.state {
            case "SUCCESS":
                unconfirmedIn[server.key] = nil
                state = .idle
                // Only those that were not there.
                notices.show(status.totalManga == 0 ? String(localized: "Backup restored") : String(localized: "Backup restored: \(status.totalManga) manga"))
                return await restored()
            case "FAILURE": return end(String(localized: "The restore failed; check the server log"))
            default:
                let step = switch status.state {
                case "RESTORING_CATEGORIES": String(localized: "Categories")
                case "RESTORING_MANGA": String(localized: "Manga")
                case "RESTORING_META": String(localized: "Extra data")
                case "RESTORING_SETTINGS": String(localized: "Settings")
                default: String(localized: "Preparing")
                }
                state = .restoring("\(step) · " + String(localized: "\(status.mangaProgress) of \(status.totalManga)"),
                                   Double(status.mangaProgress) / Double(max(1, status.totalManga)))
            }
        }
    }

    private func end(_ reason: String) {
        unconfirmedIn[server.key] = nil
        fail(reason)
    }

    private func fail(_ reason: String) {
        state = .idle
        notices.show(String(localized: "Error: \(reason)"))
    }

    // MARK: Creating

    func create(at url: URL) async {
        isCreating = true
        defer { isCreating = false }
        do {
            let file = try await api.createBackup()
            try await Self.write(file, to: url)
            notices.show(String(localized: "Backup saved (\(file.count / 1024) KB)"))
        } catch { notices.show(String(localized: "Error: \(error.localizedDescription)")) }
    }
}
