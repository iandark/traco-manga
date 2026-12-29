import Foundation

/// A service that keeps what was read, such as AniList.
struct Tracker: Decodable, Identifiable, Sendable {
    struct Status: Decodable, Hashable, Sendable {
        let name: String
        let value: Int
    }

    let id: Int
    let name: String
    let icon: String?
    let isLoggedIn: Bool
    /// Nil for those that take a user and a password.
    let authUrl: String?
    let scores: [String]
    let statuses: [Status]
}

/// A manga in a tracker.
struct TrackRecord: Decodable, Identifiable, Sendable {
    let id: Int
    let trackerId: Int
    let title: String
    let status: Int
    let lastChapterRead: Double
    /// 0 if unknown.
    let totalChapters: Int
    let displayScore: String
    private let remoteUrl: String?

    var webPage: URL? { remoteUrl.flatMap(URL.init).flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0 : nil } }
}

struct TrackResult: Decodable, Identifiable, Sendable {
    let remoteId: String
    let title: String
    let coverUrl: String?
    let publishingType: String?
    let startDate: String?
    let totalChapters: Int
    var id: String { remoteId }
}

enum TrackChange { case status(Int), score(String), chapter(Double) }

extension API {
    func trackers() async throws -> [Tracker] {
        struct Answer: Decodable { let trackers: Nodes<Tracker> }
        let answer: Answer = try await query(
            "{ trackers { nodes { id name icon isLoggedIn authUrl scores statuses { name value } } } }")
        return answer.trackers.nodes
    }

    /// With the address to which the service sent the browser.
    func logIn(to tracker: Int, callback: String) async throws {
        try await run("loginTrackerOAuth", """
            mutation($id: Int!, $url: String!) { loginTrackerOAuth(input: { trackerId: $id, callbackUrl: $url }) { clientMutationId } }
            """, ["id": tracker, "url": callback])
    }

    func logIn(to tracker: Int, user: String, password: String) async throws {
        try await run("loginTrackerCredentials", """
            mutation($id: Int!, $u: String!, $p: String!) {
                loginTrackerCredentials(input: { trackerId: $id, username: $u, password: $p }) { clientMutationId }
            }
            """, ["id": tracker, "u": user, "p": password])
    }

    func logOut(of tracker: Int) async throws {
        try await run("logoutTracker",
                      "mutation($id: Int!) { logoutTracker(input: { trackerId: $id }) { clientMutationId } }", ["id": tracker])
    }

    func trackRecords(ofManga id: Int) async throws -> [TrackRecord] {
        struct Answer: Decodable { let trackRecords: Nodes<TrackRecord> }
        let answer: Answer = try await query("""
            query($id: Int!) {
                trackRecords(condition: { mangaId: $id }) {
                    nodes { id trackerId title status lastChapterRead totalChapters displayScore remoteUrl }
                }
            }
            """, ["id": id])
        return answer.trackRecords.nodes
    }

    func search(_ tracker: Int, _ text: String) async throws -> [TrackResult] {
        struct Answer: Decodable {
            struct Results: Decodable { let trackSearches: [TrackResult] }
            let searchTracker: Results
        }
        let answer: Answer = try await query("""
            query($id: Int!, $q: String!) {
                searchTracker(input: { trackerId: $id, query: $q }) {
                    trackSearches { remoteId title coverUrl publishingType startDate totalChapters }
                }
            }
            """, ["id": tracker, "q": text])
        return answer.searchTracker.trackSearches
    }

    func bind(_ manga: Int, to remote: String, in tracker: Int) async throws {
        try await run("bindTrack", """
            mutation($m: Int!, $t: Int!, $r: LongString!) {
                bindTrack(input: { mangaId: $m, trackerId: $t, remoteId: $r }) { clientMutationId }
            }
            """, ["m": manga, "t": tracker, "r": remote])
    }

    func unbind(_ record: Int) async throws {
        try await run("unbindTrack",
                      "mutation($id: Int!) { unbindTrack(input: { recordId: $id }) { clientMutationId } }", ["id": record])
    }

    func change(_ record: Int, _ change: TrackChange) async throws {
        var variables: [String: Any] = ["id": record]
        switch change {
        case .status(let status): variables["status"] = status
        case .score(let score): variables["score"] = score
        case .chapter(let chapter): variables["ch"] = chapter
        }
        // What is not in the variables stays as it is.
        try await run("updateTrack", """
            mutation($id: Int!, $status: Int, $score: String, $ch: Float) {
                updateTrack(input: { recordId: $id, status: $status, scoreString: $score, lastChapterRead: $ch }) { clientMutationId }
            }
            """, variables)
    }

    func trackProgress(_ manga: Int) async throws {
        try await run("trackProgress",
                      "mutation($id: Int!) { trackProgress(input: { mangaId: $id }) { clientMutationId } }", ["id": manga])
    }
}
