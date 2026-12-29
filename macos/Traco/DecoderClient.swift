import Foundation
import IOSurface

/// The app's side of the decoder service, for one book. Requests go one at a time, so that when the
/// service stops, the one that stopped it is known and only that page fails.
actor DecoderClient {
    private enum Document {
        case archive(String)
        case pdf(FileHandle)
    }

    /// Unsafe only for the compiler: a connection may be used from any thread.
    private nonisolated(unsafe) let connection: NSXPCConnection
    private var document: Document?
    private var last: Task<Void, Never>?

    init() {
        connection = NSXPCConnection(serviceName: decoderServiceName)
        connection.remoteObjectInterface = NSXPCInterface(with: (any DecoderProtocol).self)
        connection.resume()
    }

    deinit { connection.invalidate() }

    /// Closes the document; the service deletes what it extracted. Requests under way fail.
    nonisolated func close() { connection.invalidate() }

    /// Deletes what earlier runs left behind, once. Every archive waits for it.
    static let leftoversDeleted = Task {
        let client = DecoderClient()
        let _: Void? = try? await client.ask { service, reply in service.deleteLeftovers { reply((), $0) } }
        client.close()
    }

    /// Opens an archive and returns its number of pages.
    func openArchive(_ file: FileHandle) async throws -> Int {
        await Self.leftoversDeleted.value
        return try await sendArchive(file)
    }

    private func sendArchive(_ file: FileHandle) async throws -> Int {
        try await inTurn {
            let (identifier, count): (String, Int) = try await self.ask { service, reply in
                service.openArchive(file) { reply(($0, $1), $2) }
            }
            await self.opened(.archive(identifier))
            return count
        }
    }

    func openPDF(_ file: FileHandle) async throws -> Int {
        try await inTurn {
            let count: Int = try await self.ask { service, reply in service.openPDF(file) { reply($0, $1) } }
            await self.opened(.pdf(file))
            return count
        }
    }

    func page(_ index: Int) async throws -> IOSurface {
        try await inTurn {
            do {
                return try await self.requestPage(index)
            } catch DecoderError.notOpen {
                try await self.reopen()
                return try await self.requestPage(index)
            }
        }
    }

    func image(_ file: FileHandle) async throws -> IOSurface {
        try await inTurn { try await self.surface { $0.image(file, reply: $1) } }
    }

    func cover(_ file: FileHandle, width: Int, height: Int) async throws -> IOSurface {
        try await inTurn { try await self.surface { $0.cover(file, width: width, height: height, reply: $1) } }
    }

    private func opened(_ document: Document) { self.document = document }

    private func requestPage(_ index: Int) async throws -> IOSurface {
        try await surface { $0.page(index, reply: $1) }
    }

    /// Gives the document to the service that replaced one that stopped.
    private func reopen() async throws {
        switch document {
        case nil: throw DecoderError.notOpen
        case .archive(let identifier):
            let _: Void = try await ask { service, reply in service.resumeArchive(identifier) { reply((), $0) } }
        case .pdf(let file):
            let _: Int = try await ask { service, reply in service.openPDF(file) { reply($0, $1) } }
        }
    }

    /// Runs after the requests made before. One cancelled while it waits is never sent.
    private func inTurn<T: Sendable>(_ request: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = last
        let task = Task {
            await previous?.value
            try Task.checkCancellation()
            return try await request()
        }
        last = Task { _ = await task.result }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func surface(_ body: (any DecoderProtocol, @escaping @Sendable (IOSurface?, Int) -> Void) -> Void) async throws -> IOSurface {
        let surface: IOSurface? = try await ask(body)
        guard let surface else { throw DecoderError.stopped }
        return surface
    }

    private func ask<T: Sendable>(_ body: (any DecoderProtocol, @escaping @Sendable (T, Int) -> Void) -> Void) async throws -> T {
        let started = ContinuousClock.now
        return try await withCheckedThrowingContinuation { continuation in
            // Exactly one of the two is called: the reply, or this handler.
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                let closed = (error as? CocoaError)?.code == .xpcConnectionInvalid
                let slow = ContinuousClock.now - started >= .seconds(pageTimeout)
                continuation.resume(throwing: closed ? DecoderError.cancelled : slow ? .tooSlow : .stopped)
            }
            guard let service = proxy as? any DecoderProtocol else { return continuation.resume(throwing: DecoderError.stopped) }
            body(service) { value, code in
                if code == 0 { continuation.resume(returning: value) } else {
                    continuation.resume(throwing: DecoderError(rawValue: code) ?? .stopped)
                }
            }
        }
    }
}
