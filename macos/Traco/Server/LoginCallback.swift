import Foundation
import Network

/// Where the browser brings the answer of a login. The server is registered in the services with a page of
/// suwayomi.org, which sends the browser on to the address in `state`: a port of this computer, open only
/// meanwhile.
@MainActor final class LoginCallback {
    private let listener: NWListener
    private let answers: AsyncStream<String>
    private let answer: AsyncStream<String>.Continuation
    /// New for each attempt: only the browser sent by it knows it, so neither another program nor the tab of
    /// an earlier attempt completes it.
    let path = "/callback/" + (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    private var address: String { "http://127.0.0.1:\(listener.port!.rawValue)" }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        (answers, answer) = AsyncStream.makeStream()
        listener.newConnectionHandler = { [weak self] connection in
            connection.start(queue: .main)
            Task { @MainActor in await self?.serve(connection) }
        }
        let (states, state) = AsyncThrowingStream<Void, any Error>.makeStream()
        listener.stateUpdateHandler = {
            switch $0 {
            case .ready: state.finish()
            case .failed(let error), .waiting(let error): state.finish(throwing: error)
            default: break
            }
        }
        listener.start(queue: .main)
        for try await _ in states {}
        try Task.checkCancellation()
    }

    deinit { listener.cancel() }

    /// The page of the service, told to bring the browser back here.
    func page(_ service: String) -> URL? {
        let state = try? JSONSerialization.data(withJSONObject: ["redirectUrl": address + path, "clientName": "Traçô"], options: [.sortedKeys, .withoutEscapingSlashes])
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        guard let text = state.map({ String(decoding: $0, as: UTF8.self) })?.addingPercentEncoding(withAllowedCharacters: unreserved),
              let url = URL(string: "\(service)&state=\(text)"), url.scheme == "https" else { return nil }
        return url
    }

    /// The whole address that the browser asked for; nil if it was cancelled.
    func wait(_ limit: Duration = .seconds(300)) async throws -> String? {
        let timer = Task { [answer] in
            try await Task.sleep(for: limit)
            answer.finish()
        }
        defer { timer.cancel() }
        for await url in answers { return url }
        if Task.isCancelled { return nil }
        throw APIError(message: String(localized: "the login was not completed in time"))
    }

    func isAnswer(_ target: String) -> Bool {
        guard target.hasPrefix(path) else { return false }
        return target.dropFirst(path.count).first.map { "?/#".contains($0) } ?? true
    }

    private func serve(_ connection: NWConnection) async {
        let timer = Task {
            try await Task.sleep(for: .seconds(10))
            connection.cancel()
        }
        defer { timer.cancel() }
        // Only the first line matters, and a longer one is not an answer.
        var received = Data()
        while !received.contains(UInt8(ascii: "\n")), received.count < 8192 {
            let part = await withCheckedContinuation { done in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in done.resume(returning: data) }
            }
            guard let part else { return connection.cancel() }
            received += part
        }
        let target = String(decoding: received.prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self).split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        // Browsers also ask for an icon.
        let isAnswer = isAnswer(target)
        let body = isAnswer ? Self.page : ""
        let head = "HTTP/1.1 \(isAnswer ? "200 OK" : "404 Not Found")\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((head + body).utf8), isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
        if isAnswer { answer.yield(address + target) }
    }

    /// The server did not check the answer yet: the app tells whether the login worked.
    private static var page: String {
        """
        <!doctype html><meta charset=utf-8><title>Traçô</title><meta name=color-scheme content="light dark">
        <body style="font-family:system-ui;display:grid;place-items:center;height:100vh;margin:0"><div style="text-align:center">
        <h2>\(String(localized: "Answer received"))</h2><p>\(String(localized: "You can close this tab; Traçô shows whether the login worked."))</p></div>
        """
    }
}
