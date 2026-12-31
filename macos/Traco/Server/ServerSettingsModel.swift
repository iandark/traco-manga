import Foundation

/// The settings of the server. Changes are sent one at a time, so that the last value chosen is the last
/// one that the server gets. The rules are those of `Saving`, in linux/src/settings.rs.
@MainActor @Observable final class ServerSettingsModel: Loader {
    private(set) var values: ServerSettings?
    private(set) var version = ""
    private(set) var failure: String?
    private let server: Server
    @ObservationIgnored private var unsaved: [(key: String, value: any Sendable)] = []
    @ObservationIgnored private var isSending = false
    /// What is shown may not be what the server has, until it loads again.
    @ObservationIgnored private var isOutdated = false

    init(server: Server) { self.server = server }

    func load() async {
        guard let api = server.api else { return }
        // Its answer could be from before the change being sent: after it.
        if isSending { return isOutdated = true }
        let reason = await load({ try await api.settings() }) {
            (values, version) = $0
            isOutdated = false
        }
        if let reason { failure = String(localized: "Error reading settings: \(reason)") }
    }

    func set<T: Sendable>(_ path: WritableKeyPath<ServerSettings, T>, _ key: String, _ value: T) {
        values?[keyPath: path] = value
        failure = nil
        // An answer on its way would bring the old value back.
        ignoreLoads()
        if let index = unsaved.firstIndex(where: { $0.key == key }) { unsaved[index].value = value } else { unsaved.append((key, value)) }
        if isSending { return }
        isSending = true
        Task {
            while !unsaved.isEmpty {
                let (key, value) = unsaved.removeFirst()
                do {
                    guard let api = server.api else { throw ServerGone() }
                    try await api.setSetting(key, value)
                } catch {
                    isOutdated = true
                    failure = String(localized: "Error saving: \(error.localizedDescription)")
                }
            }
            isSending = false
            if isOutdated { await load() }
        }
    }

    func clear() {
        (values, version, failure) = (nil, "", nil)
        unsaved = []
        reset()
    }
}
