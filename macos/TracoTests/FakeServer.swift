import Foundation
import Network
import Testing
@testable import Traco

/// A Suwayomi stand-in, answering as the pinned one does: the one of linux/src/progress.rs.
@MainActor final class FakeServer {
    /// Chapter → where it is, as saved. Missing: page 0, not read.
    var chapters: [Int: ReadingPosition] = [:]
    var pageCounts: [Int: Int] = [:]
    /// Chapters whose changes the server refuses.
    var failing: Set<Int> = []
    /// One line per change, in order.
    private(set) var log: [String] = []
    /// When set, the answer to everything; the last one repeats.
    var answers: [String] = []
    /// When set, sent instead of anything else, as a file.
    var file: Data?
    /// Asked first, with the whole request, for an answer to it.
    var respond: ((String) -> String?)?
    /// When set, everything is sent there.
    var redirect: String?
    private(set) var authorizations: Set<String?> = []

    /// Holds the next request with this text about this chapter: a change before it is made, the
    /// pages with their answer ready. Without a chapter, one that `respond` answers, with its answer ready.
    private var held: (text: String, chapter: Int?)?
    private var hasArrived = false
    private var timesLetGo = 0

    private let listener: NWListener
    private(set) var base = ""
    var api: API { API(base: base, user: "traco", password: "secret") }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            Task { @MainActor in await self?.answer(connection) }
        }
        let (states, state) = AsyncThrowingStream<Void, any Error>.makeStream()
        listener.stateUpdateHandler = {
            switch $0 {
            case .ready: state.finish()
            case .failed(let error), .waiting(let error): state.finish(throwing: error)
            case .cancelled: state.finish(throwing: CancellationError())
            default: break
            }
        }
        listener.start(queue: .main)
        for try await _ in states {}
        base = "http://127.0.0.1:\(listener.port!.rawValue)"
    }

    deinit { listener.cancel() }

    /// The app connected to it, as to another server.
    func connected() async throws -> Server {
        answers = [#"{"data":{"aboutServer":{"version":"v2"}}}"#]
        let server = Server(address: try ServerAddress(typed: base, user: ""))
        server.start()
        try await wait { server.api != nil }
        return server
    }

    func hold(_ text: String, chapter: Int? = nil) { (held, hasArrived) = ((text, chapter), false) }
    func waitForHeld(_ location: SourceLocation = #_sourceLocation) async {
        let end = ContinuousClock.now + .seconds(20)
        while !hasArrived, ContinuousClock.now < end {
            do { try await Task.sleep(for: .milliseconds(5)) } catch { return }
        }
        if !hasArrived { Issue.record("never asked: \(held.map { "\($0.text) of \($0.chapter.map(String.init) ?? "any")" } ?? "nothing held")", sourceLocation: location) }
    }
    func letGo() {
        held = nil
        timesLetGo += 1
    }

    func position(_ chapter: Int) -> ReadingPosition { chapters[chapter] ?? .init(page: 0, isRead: false) }
    private func pageCount(_ chapter: Int) -> Int { pageCounts[chapter] ?? 100 }

    private func answer(_ connection: NWConnection) async {
        var received = Data(), end: Range<Data.Index>?
        while end == nil {
            guard let part = await receive(connection) else { return connection.cancel() }
            received += part
            end = received.range(of: Data("\r\n\r\n".utf8))
        }
        let head = String(decoding: received[..<end!.lowerBound], as: UTF8.self)
        func header(_ name: String) -> String? {
            head.split(separator: "\r\n").first { $0.lowercased().hasPrefix(name + ":") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: .whitespaces) }
        }
        authorizations.insert(header("authorization"))
        var body = received[end!.upperBound...]
        while body.count < Int(header("content-length") ?? "0")! {
            guard let part = await receive(connection) else { return connection.cancel() }
            body += part
        }
        let request = head + "\r\n\r\n" + String(decoding: body, as: UTF8.self), answer = respond?(request)
        if answer != nil, let held, held.chapter == nil, request.contains(held.text) {
            self.held = nil
            await stay()
        }
        let reply = if let answer { Data(answer.utf8) } else if let file { file } else if !answers.isEmpty {
            Data((answers.count > 1 ? answers.removeFirst() : answers[0]).utf8)
        } else { await reply(to: Data(body)) }
        let status = redirect.map { "302 Found\r\nLocation: \($0)" } ?? "200 OK"
        let top = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(reply.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(top.utf8) + reply, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func receive(_ connection: NWConnection) async -> Data? {
        await withCheckedContinuation { done in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, _, _ in done.resume(returning: data) }
        }
    }

    private func reply(to body: Data) async -> Data {
        guard let request = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let query = request["query"] as? String else { return Data() }
        let variables = request["variables"] as? [String: Any] ?? [:]
        let ids = (variables["id"] as? Int).map { [$0] } ?? variables["ids"] as? [Int] ?? []
        let isOpening = query.contains("fetchChapterPages")
        var isHeld = false
        if let held, let chapter = held.chapter, query.contains(held.text), ids.contains(chapter) { (isHeld, self.held) = (true, nil) }
        if isHeld, !isOpening { await stay() }
        if query.contains("trackProgress") {
            log.append("track \(ids[0])")
            return Data(#"{"data":{"trackProgress":{"clientMutationId":null}}}"#.utf8)
        }

        let isRefused = !isOpening && ids.contains(where: failing.contains)
        let data: [String: Any]
        if isOpening {
            let id = ids[0]
            data = ["fetchChapterPages": ["pages": (0..<pageCount(id)).map { "/page/\(id)/\($0)" },
                                          "chapter": ["lastPageRead": position(id).page, "isRead": position(id).isRead]]]
            if isHeld { await stay() }
        } else {
            // Something else, that was only held.
            guard let isRead = variables["read"] as? Bool else { return Data() }
            let page = variables["page"] as? Int
            log.append((page.map { "progress \(ids[0]):\($0)" } ?? "read \(ids) \(isRead)") + (isRefused ? " refused" : ""))
            if !isRefused { for id in ids { chapters[id] = .init(page: max(0, min(page ?? 0, pageCount(id))), isRead: isRead) } }
            let saved = ids.map { ["id": $0, "isRead": position($0).isRead, "lastPageRead": position($0).page, "pageCount": pageCount($0)] as [String: Any] }
            data = page == nil ? ["updateChapters": ["chapters": saved]] : ["updateChapter": ["chapter": saved[0]]]
        }
        return try! JSONSerialization.data(withJSONObject: isRefused ? ["errors": [["message": "refused"]]] : ["data": data])
    }

    /// Not forever: a test that fails before `letGo` must not leave this server waiting.
    private func stay() async {
        let before = timesLetGo, end = ContinuousClock.now + .seconds(60)
        hasArrived = true
        while timesLetGo == before, ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor func wait(until isDone: () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(20)
    while !isDone(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    try #require(isDone())
}
