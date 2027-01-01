import Foundation

/// Sends the reading progress, one change at a time and in order, and keeps each position until the
/// server confirms it. The rules are those of linux/src/progress.rs.
///
/// In the main actor so that a position is numbered and queued at once, in the order it was read.
@MainActor final class ProgressQueue {
    enum Outcome {
        /// The server confirmed every position.
        case saved
        /// One could not be saved, even after a retry.
        case failed
        /// Nothing failed, but one queued later is not confirmed yet.
        case pending
        /// The server did not finish in time; what is queued may still be sent.
        case timedOut
    }

    private struct Entry {
        let manga: Int
        let position: ReadingPosition
        let number: Int
        /// Sent only while the chapter has this many manual marks; nil: whatever was marked, as it is
        /// what the reader did since.
        let marks: Int?
        var failed = false
    }

    /// Changes when the server starts again, in another port.
    var api: API
    /// The newest position of each chapter that the server does not have yet.
    private var entries: [Int: Entry] = [:]
    /// How many manual marks of each chapter the server confirmed.
    private var marks: [Int: Int] = [:]
    private var lastNumber = 0
    private var last: Task<Void, Never>?
    /// The requests to the trackers, one at a time too, but apart: a slow one does not hold the positions.
    private var lastTracking: Task<Void, Never>?

    init(api: API) { self.api = api }

    /// Taken before the position a chapter opens at is read, it tells later whether that position is
    /// out of date.
    func marks(of chapter: Int) -> Int { marks[chapter] ?? 0 }

    /// Queues a position, in place of an older one of the chapter. With `marks`, it is dropped if a
    /// manual mark was saved since: decided when its turn comes.
    func save(manga: Int, chapter: Int, _ position: ReadingPosition, marks: Int? = nil) {
        lastNumber += 1
        entries[chapter] = Entry(manga: manga, position: position, number: lastNumber, marks: marks)
        send(chapter, lastNumber)
    }

    /// Sends again the position of a chapter that the server does not have, under its own number: a
    /// mark queued before keeps replacing it. Returns it.
    func resend(_ chapter: Int) -> ReadingPosition? {
        guard let entry = entries[chapter] else { return nil }
        entries[chapter]?.failed = false
        send(chapter, entry.number)
        return entry.position
    }

    /// Marks chapters by hand, after the progress queued so far, which would otherwise overwrite it.
    func setRead(_ chapters: [Int], _ isRead: Bool) async throws {
        let before = lastNumber
        try await inTurn { [self] () -> Result<Void, any Error> in
            do { try await api.setRead(chapters, isRead) } catch { return .failure(error) }
            for chapter in chapters {
                marks[chapter, default: 0] += 1
                if let entry = entries[chapter], entry.number <= before { entries[chapter] = nil }
            }
            return .success(())
        }.value.get()
    }

    /// Asks the server to send the progress of a manga to its trackers, once it has every position. Not
    /// if one could not be saved, so that they never get what the server does not have.
    func track(_ manga: Int) {
        _ = inTurn { [self] in
            switch state(manga) {
            case .saved:
                let previous = lastTracking
                lastTracking = Task {
                    await previous?.value
                    await twice { try await api.trackProgress(manga) }
                }
            // One queued after this: tracked after that one.
            case .pending: track(manga)
            case .failed, .timedOut: break
            }
        }
    }

    /// Tells, once what is queued so far was sent, whether the server has every position of the
    /// manga, or of all of them.
    func flush(ofManga manga: Int? = nil) -> Task<Outcome, Never> { inTurn { [self] in state(manga) } }

    /// The same, but without waiting longer than `limit`.
    func outcome(ofManga manga: Int? = nil, within limit: Duration) async -> Outcome {
        await Self.outcome(of: flush(ofManga: manga), within: limit)
    }

    /// Before the server stops: every position first, and then the trackers, in what is left of `limit`.
    func finish(within limit: Duration) async {
        let end = ContinuousClock.now + limit
        _ = await outcome(within: limit)
        guard let lastTracking else { return }
        _ = await Self.outcome(of: Task { await lastTracking.value; return .saved }, within: end - .now)
    }

    static func outcome(of answer: Task<Outcome, Never>, within limit: Duration) async -> Outcome {
        let (outcomes, first) = AsyncStream<Outcome>.makeStream()
        Task { first.yield(await answer.value) }
        let timer = Task {
            try await Task.sleep(for: limit)
            first.yield(.timedOut)
        }
        defer { timer.cancel() }
        for await outcome in outcomes { return outcome }
        return .timedOut   // Cancelled.
    }

    private func state(_ manga: Int?) -> Outcome {
        let waiting = entries.values.filter { manga == nil || $0.manga == manga }
        return waiting.isEmpty ? .saved : waiting.contains(where: \.failed) ? .failed : .pending
    }

    private func send(_ chapter: Int, _ number: Int) {
        _ = inTurn { [self] in
            // Replaced by a newer position, whose turn comes later, or by a manual mark.
            guard let entry = entries[chapter], entry.number == number else { return }
            if let known = entry.marks, known != marks(of: chapter) { return entries[chapter] = nil }
            let isSaved = await twice { try await api.setProgress(chapter, entry.position) }
            // A newer one, queued meanwhile, decides.
            guard entries[chapter]?.number == number else { return }
            if isSaved { entries[chapter] = nil } else { entries[chapter]?.failed = true }
        }
    }

    /// Tries again once. Returns whether it worked.
    @discardableResult private func twice(_ request: () async throws -> Void) async -> Bool {
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(500)) }
            if (try? await request()) != nil { return true }
        }
        return false
    }

    private func inTurn<T: Sendable>(_ job: @escaping @MainActor () async -> T) -> Task<T, Never> {
        let previous = last
        let task = Task {
            await previous?.value
            return await job()
        }
        last = Task { _ = await task.value }
        return task
    }
}
