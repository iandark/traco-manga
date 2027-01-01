import Foundation

/// Suwayomi-Server running in the Java that comes with the app, under the supervisor.
@MainActor final class ServerProcess {
    enum Failure: Error {
        case stopped(Int32)
        case tooSlow
        /// See `hasStartupRace`.
        case startupRace
    }

    /// What to run. Changed only by the tests.
    struct Program: Sendable {
        var java = Bundle.main.resourceURL!.appending(path: "java/\(architecture)/bin/java")
        /// Of the arguments, only their file is on the command line, which any user of the computer sees.
        var arguments: @Sendable (_ file: String) -> [String] = { ["@" + $0] }

        #if arch(arm64)
        private static let architecture = "arm64"
        #else
        private static let architecture = "x86_64"
        #endif
    }

    let api: API
    /// The status with which it ended.
    let ended: Task<Int32, Never>
    private(set) var status: Int32?
    private let process = Process()
    /// The supervisor ends the server when this closes, also because the app is gone.
    private let lifeline = Pipe()
    private let files: ServerFiles
    private let arguments: URL

    init(_ files: ServerFiles, _ program: Program = Program()) throws {
        self.files = files
        try FileManager.default.createDirectory(at: files.data, withIntermediateDirectories: true)
        let port = try Self.freePort(), password = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        api = API(base: "http://127.0.0.1:\(port)", user: "traco", password: password)

        arguments = files.folder.appending(component: "arguments")
        try? FileManager.default.removeItem(at: arguments)
        guard FileManager.default.createFile(atPath: arguments.path, contents: Data(Self.options(files, port, password).utf8),
                                             attributes: [.posixPermissions: 0o600]),
              FileManager.default.createFile(atPath: files.log.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let log = try FileHandle(forWritingTo: files.log)
        defer { try? log.close() }

        process.executableURL = Bundle.main.url(forAuxiliaryExecutable: "Supervisor")
        process.arguments = [program.java.path] + program.arguments(arguments.path)
        process.currentDirectoryURL = files.data
        process.standardInput = lifeline
        process.standardOutput = log
        process.standardError = log
        let (statuses, end) = AsyncStream<Int32>.makeStream()
        process.terminationHandler = { end.yield($0.terminationStatus) }
        ended = Task {
            for await status in statuses { return status }
            return -1
        }
        do { try process.run() } catch {
            end.finish()
            try? FileManager.default.removeItem(at: arguments)
            throw error
        }
        Task { [weak self, ended] in
            let status = await ended.value
            self?.status = status
        }
    }

    /// One option per line, as `java @file` reads them. The ones of linux/src/server.rs, and the password.
    private static func options(_ files: ServerFiles, _ port: UInt16, _ password: String) -> String {
        let settings = ["ip": "127.0.0.1", "port": String(port), "rootDir": files.data.path, "webUIEnabled": "false",
                        "initialOpenInBrowserEnabled": "false", "systemTrayEnabled": "false", "kcefEnabled": "false",
                        "authMode": "BASIC_AUTH", "authUsername": "traco", "authPassword": password]
        let options = settings.map { "-Dsuwayomi.tachidesk.config.server.\($0)=\($1)" }
            + ["-XX:+UseSerialGC", "-Xmx384m", "-XX:TieredStopAtLevel=1", "-XX:ReservedCodeCacheSize=64m", "-Xss512k", "-jar", files.jar.path]
        return options.map { "\"\($0.replacing("\\", with: "\\\\").replacing("\"", with: "\\\""))\"\n" }.joined()
    }

    /// A port that was free just now.
    private static func freePort() throws -> UInt16 {
        let socket = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(socket) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socket, $0, size) == 0 ? getsockname(socket, $0, &size) : -1 }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EADDRINUSE) }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Waits until it answers. If it does not, it is ended.
    func ready(within limit: Duration = .seconds(120)) async throws {
        defer { try? FileManager.default.removeItem(at: arguments) }
        let end = ContinuousClock.now + limit
        do {
            while !(await api.ping()) {
                try Task.checkCancellation()
                if let status { throw Failure.stopped(status) }
                if await Self.hasStartupRace(files.log) { throw Failure.startupRace }
                if ContinuousClock.now > end { throw Failure.tooSlow }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            await stop()
            throw error
        }
    }

    /// Suwayomi v2.4.2373 may use its settings, in one thread, before the other one has read them. It
    /// then goes on without ever answering. Seen once in 49 starts, the first after the download.
    @concurrent private nonisolated static func hasStartupRace(_ log: URL) async -> Bool {
        guard let log = try? String(contentsOf: log, encoding: .utf8) else { return false }
        return log.contains("Could not initialize class suwayomi.")
    }

    /// Asks it to end, which it does also if the app ends right after.
    func requestStop() { try? lifeline.fileHandleForWriting.close() }

    func stop() async {
        requestStop()
        status = await ended.value
    }
}
