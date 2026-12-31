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
    @ObservationIgnored private(set) var unconfirmed: Unconfirmed?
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
            do {
                switch try await api.restoreStatus(id)?.state {
                case nil, "SUCCESS", "FAILURE":
                    unconfirmed = nil
                    await pick()
                default: await follow(id)
                }
            } catch { state = .unsure }
        }
    }

    /// Over one not confirmed, which is still asked about if this one does not start.
    func startAnyway() async { await pick() }

    func cancel() { state = .idle }

    private var api: API { get throws { if let api = server.api { api } else { throw ServerGone() } } }

    private func pick() async {
        state = .checking
        guard let url = await choose() else { return state = .idle }
        do {
            let file = try Data(contentsOf: url), missing = try await api.validateBackup(url.lastPathComponent, file)
            state = .ready(Backup(name: url.lastPathComponent, file: file, missingSources: missing.sources, missingTrackers: missing.trackers))
        } catch { fail(error.localizedDescription) }
    }

    func restore(_ backup: Backup) async {
        state = .restoring(String(localized: "Uploading…"), nil)
        guard let api = server.api else { return fail(ServerGone().localizedDescription) }
        do throws(RestoreError) {
            let id = try await api.restoreBackup(backup.name, backup.file)
            unconfirmed = nil
            await follow(id)
        } catch {
            if case .unconfirmed = error { unconfirmed = .sent }
            fail(error.message)
        }
    }

    /// Until it ends, or until the server stops answering or the restore stops advancing for too long.
    private func follow(_ id: String) async {
        state = .restoring(String(localized: "Restoring…"), nil)
        var failures = 0, last: RestoreStatus?, changed = ContinuousClock.now
        func lose(_ reason: String) {
            unconfirmed = .started(id)
            state = .idle
            notices.show(String(localized: "Stopped following the restore: \(reason). Check the library later."))
        }
        while true {
            try? await Task.sleep(for: interval)
            guard let api = server.api else { return lose(ServerGone().localizedDescription) }
            let status: RestoreStatus?
            do { status = try await api.restoreStatus(id) } catch {
                failures += 1
                if failures >= 15 { return lose(error.localizedDescription) }
                continue
            }
            failures = 0
            // The server started again, and it ended with it.
            guard let status else { return end(String(localized: "restore not found")) }
            if status != last { (last, changed) = (status, .now) } else if ContinuousClock.now > changed + .seconds(600) {
                return lose(String(localized: "Timed out"))
            }
            switch status.state {
            case "SUCCESS":
                unconfirmed = nil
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
        unconfirmed = nil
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
            try file.write(to: url, options: .atomic)
            notices.show(String(localized: "Backup saved (\(file.count / 1024) KB)"))
        } catch { notices.show(String(localized: "Error: \(error.localizedDescription)")) }
    }
}
