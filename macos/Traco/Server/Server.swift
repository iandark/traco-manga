import Foundation

/// The server that the library and the history come from: the included one, or another one. Starts on
/// the first screen that needs it, never for a local file.
@MainActor @Observable final class Server {
    enum State {
        case stopped
        /// What it is doing, and how much of it is done, if known.
        case starting(String, Double?)
        case ready
        /// For another server to take its place, or for good: the app is ending. Nothing starts it now,
        /// not even a screen that needs it.
        case stopping
        case failed(title: String, reason: String)
    }

    private(set) var state = State.stopped
    /// The progress not saved yet outlives the server, which may stop and start again.
    private(set) var progress: ProgressQueue?
    var api: API? { if case .ready = state { progress?.api } else { nil } }
    private(set) var address: ServerAddress?

    /// Under which what depends on the numbers of the manga is kept.
    var key: String { address?.url ?? "" }

    /// In this computer, only those of the included server.
    var dataFolder: URL? { address == nil ? files.data : nil }
    var localFolder: URL? { dataFolder?.appending(component: "local") }

    /// Nothing starts it meanwhile. See `AppModel.launched`.
    @ObservationIgnored var isOnHold = false

    @ObservationIgnored private let files: ServerFiles
    @ObservationIgnored private let program: ServerProcess.Program
    @ObservationIgnored private var process: ServerProcess?
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// SwiftUI may draw a screen that needs the server when told that `state` will change, before it does: that
    /// screen still sees it stopped, and asks again. Two servers cannot have the same data open.
    @ObservationIgnored private var isStarting = false

    init(address: ServerAddress? = nil, files: ServerFiles = .standard, program: ServerProcess.Program = .init()) {
        self.address = address
        self.files = files
        self.program = program
    }

    /// Starts it, unless it is starting or running.
    func start() {
        if isOnHold || isStarting { return }
        switch state {
        case .starting, .ready, .stopping: return
        case .stopped, .failed: break
        }
        isStarting = true
        defer { isStarting = false }
        state = .starting(String(localized: "Starting server…"), nil)
        starting = Task {
            do {
                let api = if let address { try await connect(to: address) } else { try await startIncluded() }
                try Task.checkCancellation()
                if let progress { progress.api = api } else { progress = ProgressQueue(api: api) }
                state = .ready
            } catch {
                if Task.isCancelled { return }
                state = .failed(title: String(localized: "Could not start the server"), reason: describe(error))
            }
        }
    }

    private func connect(to address: ServerAddress) async throws -> API {
        let api = API(base: address.url, user: address.user, password: try await address.password())
        guard await api.ping() else {
            throw APIError(message: String(localized: "The server at \(address.url) does not answer, or did not accept the user and the password."))
        }
        return api
    }

    private func startIncluded() async throws -> API {
        if !files.hasJar {
            let status = String(localized: "Downloading Suwayomi-Server…")
            state = .starting(status, 0)
            try await files.download { [weak self] fraction in
                Task { @MainActor in
                    // One that comes late does not bring the download back.
                    if case .starting(status, let shown?) = self?.state, fraction > shown + 0.005 { self?.state = .starting(status, fraction) }
                }
            }
            state = .starting(String(localized: "Starting server…"), nil)
        }
        for attempt in 1... {
            try Task.checkCancellation()
            let process = try ServerProcess(files, program)
            self.process = process
            do { try await process.ready() } catch ServerProcess.Failure.startupRace where attempt < 3 { continue }
            Task { [weak self] in
                let status = await process.ended.value
                guard let self, self.process === process else { return }
                self.process = nil
                state = .failed(title: String(localized: "The server has stopped"), reason: describe(ServerProcess.Failure.stopped(status)))
            }
            return process.api
        }
        fatalError("not reached")
    }

    private func describe(_ error: any Error) -> String {
        switch error {
        case ServerProcess.Failure.stopped(let status):
            String(localized: "The server stopped (\(String(status))). Log: \(files.log.path)")
        case ServerProcess.Failure.tooSlow, ServerProcess.Failure.startupRace:
            String(localized: "The server did not respond in time. Log: \(files.log.path)")
        default: error.localizedDescription
        }
    }

    /// Sends the progress that waits, for up to 5 s, and ends the server. It closes its data after
    /// this returns, and after the app itself ended.
    func stop() async {
        // A server that is starting has nothing to receive.
        let isReady = if case .ready = state { true } else { false }
        starting?.cancel()
        state = .stopping
        if isReady { await progress?.finish(within: .seconds(5)) }
        let process = process
        self.process = nil
        process?.requestStop()
    }

    /// Uses another server, or the included one, from the next time that one is needed.
    func use(_ address: ServerAddress?) async {
        let process = process
        await stop()
        // Its data can only be open once.
        await process?.stop()
        // The numbers of the chapters are others.
        progress = nil
        self.address = address
        state = .stopped
    }

    /// Whether there is something to do before the app ends.
    var hasWork: Bool { process != nil || progress != nil }
}
