import Foundation

/// Lets a few requests through at a time. The time limit of a request starts only when it goes.
@MainActor final class Turnstile {
    private var free: Int
    /// For covers: what has just appeared on the screen goes ahead of what may have left it.
    private let newestFirst: Bool
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int, newestFirst: Bool = false) {
        free = count
        self.newestFirst = newestFirst
    }

    func run<T: Sendable>(_ work: @Sendable () async throws -> T) async throws -> T {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
        defer {
            if waiting.isEmpty { free += 1 } else { waiting.remove(at: newestFirst ? waiting.count - 1 : 0).resume() }
        }
        try Task.checkCancellation()
        return try await work()
    }

    /// An image of the server. The first time, the server still asks the source for it, and slow
    /// sources time out: a second attempt usually finds it there. Not smaller, if it is too large.
    func file(_ path: String, _ api: API, limit: Int64 = 64 << 20) async throws -> FileHandle {
        try await run {
            do { return try await api.file(path, limit: limit) } catch DecoderError.tooBig { throw DecoderError.tooBig } catch {
                try await Task.sleep(for: .seconds(2))
                return try await api.file(path, limit: limit)
            }
        }
    }
}
