import CryptoKit
import Foundation

/// The files of the included server: its program, downloaded on the first use, and its data.
struct ServerFiles: Sendable {
    /// A release of Suwayomi-Server, with the size and digest that the download must have.
    struct Release: Sendable {
        let url: URL
        let size: Int64
        let sha256: String
    }

    /// The one of linux/src/server.rs: a change in one must be made in the other.
    static let release = Release(
        url: URL(string: "https://github.com/Suwayomi/Suwayomi-Server/releases/download/v2.4.2373/Suwayomi-Server-v2.4.2373.jar")!,
        size: 182_957_524,
        sha256: "dd05d523cc785b7acf90c9feac0bc84c53d5fb3af5ab2a33653646e2076e5217")

    let folder: URL
    var release = Self.release

    static var standard: ServerFiles { ServerFiles(folder: .applicationSupportDirectory.appending(component: "Suwayomi")) }

    var jar: URL { folder.appending(component: release.url.lastPathComponent) }
    var data: URL { folder.appending(component: "data") }
    var log: URL { folder.appending(component: "server.log") }

    /// Its digest was checked before it got this name; with another size, the disk lost part of it.
    var hasJar: Bool { (try? jar.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == release.size }

    /// Downloads the program. It gets its name only after it is known to be the released one.
    func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let watcher = DownloadWatcher(limit: release.size, progress: progress)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let partial: URL
        do {
            let (url, response) = try await session.download(from: release.url, delegate: watcher)
            partial = url
            if let status = (response as? HTTPURLResponse)?.statusCode, status != 200 { throw APIError(message: "HTTP \(status)") }
        } catch {
            if watcher.isTooLarge { throw Self.mismatch }
            try Task.checkCancellation()
            throw APIError(message: String(localized: "Download failed: \(error.localizedDescription)"))
        }
        defer { try? FileManager.default.removeItem(at: partial) }
        guard try Self.digest(of: partial) == release.sha256 else { throw Self.mismatch }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        _ = try FileManager.default.replaceItemAt(jar, withItemAt: partial)
        // The ones of earlier versions of the app.
        for old in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where old.pathExtension == "jar" && old.lastPathComponent != jar.lastPathComponent {
            try? FileManager.default.removeItem(at: old)
        }
    }

    private static var mismatch: APIError {
        APIError(message: String(localized: "The downloaded server does not match the release; it was discarded"))
    }

    private static func digest(of url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Follows a download, and stops it when it is larger than it should be, or says that it will be.
final class DownloadWatcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let limit: Int64
    private let progress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var observation: NSKeyValueObservation?
    private var tooLarge = false

    init(limit: Int64, progress: @escaping @Sendable (Double) -> Void = { _ in }) {
        self.limit = limit
        self.progress = progress
    }

    var isTooLarge: Bool { lock.withLock { tooLarge } }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        let observation = task.observe(\.countOfBytesReceived) { [weak self] task, _ in
            guard let self else { return }
            if max(task.countOfBytesReceived, task.countOfBytesExpectedToReceive) > limit {
                lock.withLock { tooLarge = true }
                task.cancel()
            } else {
                progress(Double(task.countOfBytesReceived) / Double(limit))
            }
        }
        lock.withLock { self.observation = observation }
    }
}
