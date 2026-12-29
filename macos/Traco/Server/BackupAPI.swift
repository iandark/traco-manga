import Foundation

struct RestoreStatus: Decodable, Equatable, Sendable {
    /// IDLE, SUCCESS, FAILURE or RESTORING_ and what.
    let state: String
    let totalManga: Int
    let mangaProgress: Int
}

/// Why a restore did not start, as far as it is known.
enum RestoreError: Error, Equatable {
    /// It did not start.
    case refused(String)
    /// Sent, without a valid answer: it may have started.
    case unconfirmed(String)

    var message: String { switch self { case .refused(let text), .unconfirmed(let text): text } }
}

extension API {
    /// The sources and the trackers of a backup that this server does not have.
    func validateBackup(_ name: String, _ file: Data) async throws -> (sources: [String], trackers: [String]) {
        struct Named: Decodable { let name: String }
        struct Answer: Decodable {
            struct Validation: Decodable { let missingSources, missingTrackers: [Named] }
            let validateBackup: Validation
        }
        let answer: Answer
        do {
            answer = try Self.data(of: try await upload("""
                query($file: Upload!) {
                    validateBackup(input: { backup: $file }) { missingSources { name } missingTrackers { name } }
                }
                """, name, file, over: uploadSession()))
        } catch let error as APIError { throw APIError(message: Self.firstLine(error.message)) }
        return (answer.validateBackup.missingSources.map(\.name), answer.validateBackup.missingTrackers.map(\.name))
    }

    /// Starts to restore a backup. Returns under which name to ask about it.
    func restoreBackup(_ name: String, _ file: Data) async throws(RestoreError) -> String {
        struct Answer: Decodable {
            struct Restore: Decodable { let id: String }
            let restoreBackup: Restore
        }
        let response: Data, session: URLSession
        do { session = try await uploadSession() } catch { throw .refused(error.localizedDescription) }
        do {
            response = try await upload("mutation($file: Upload!) { restoreBackup(input: { backup: $file }) { id } }", name, file, over: session)
        } catch { throw .unconfirmed(error.localizedDescription) }
        do {
            let answer: Answer = try Self.data(of: response)
            return answer.restoreBackup.id
        } catch {
            throw Self.isRefusal(response) ? .refused(Self.firstLine(error.localizedDescription)) : .unconfirmed(error.localizedDescription)
        }
    }

    /// Only errors that each say what went wrong, and no restore. Anything else leaves it unknown whether
    /// it started, also errors next to one.
    private static func isRefusal(_ response: Data) -> Bool {
        guard let answer = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
              let errors = answer["errors"] as? [Any], !errors.isEmpty else { return false }
        let restore = (answer["data"] as? [String: Any])?["restoreBackup"]
        return (restore == nil || restore is NSNull) && errors.allSatisfy {
            (($0 as? [String: Any])?["message"] as? String)?.contains { !$0.isWhitespace } ?? false
        }
    }

    /// Nil if the server does not know it: it started again since, and the restore ended with it. An
    /// answer without the field says nothing, and is an error.
    func restoreStatus(_ id: String) async throws -> RestoreStatus? {
        let answer: [String: RestoreStatus?] = try await query(
            "query($id: String!) { restoreStatus(id: $id) { state totalManga mangaProgress } }", ["id": id], timeout: 30)
        guard let status = answer["restoreStatus"] else { throw APIError.invalid("no restoreStatus") }
        return status
    }

    func createBackup() async throws -> Data {
        struct Answer: Decodable { let url: String }
        let answer: Answer = try await mutate("createBackup", "mutation { createBackup(input: {}) { url } }")
        return try await send(request(answer.url, timeout: 90))
    }

    /// A server with a password takes files only with the cookies that it gives in the answer to another request
    /// with it: its protection against pages of other sites that would use the password kept by a browser.
    private func uploadSession() async throws -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: SameServer(), delegateQueue: nil)
        var request = try request("/api/graphql", timeout: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"query":"{ aboutServer { version } }"}"#.utf8)
        do { _ = try await send(request, over: session) } catch {
            session.invalidateAndCancel()
            throw error
        }
        return session
    }

    /// A request with a file, as the specification of GraphQL multipart requests. Ends the session.
    private func upload(_ query: String, _ name: String, _ file: Data, over session: URLSession) async throws -> Data {
        defer { session.finishTasksAndInvalidate() }
        var request = try request("/api/graphql", timeout: 90)
        let boundary = "traco-\(UUID().uuidString)"
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        var body = Data()
        func add(_ headers: String, _ content: Data) { body += Data("--\(boundary)\r\nContent-Disposition: form-data; \(headers)\r\n\r\n".utf8) + content + Data("\r\n".utf8) }
        add(#"name="operations""#, try JSONSerialization.data(withJSONObject: ["query": query, "variables": ["file": NSNull()]]))
        add(#"name="map""#, Data(#"{"0":["variables.file"]}"#.utf8))
        let name = name.components(separatedBy: CharacterSet(charactersIn: "\"\r\n")).joined(separator: "_")
        add("name=\"0\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream", file)
        request.httpBody = body + Data("--\(boundary)--\r\n".utf8)
        return try await send(request, over: session)
    }

    /// The rest is where in the server it went wrong.
    private static func firstLine(_ text: String) -> String { text.split(separator: "\n").first.map(String.init) ?? text }
}
