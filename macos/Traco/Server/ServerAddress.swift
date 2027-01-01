import Foundation
import Security

/// A Suwayomi server that is not the included one. The password is in the Keychain.
struct ServerAddress: Equatable, Sendable {
    let url: String
    let user: String

    /// Checks what was typed. HTTP only in this computer: elsewhere it would show the password and
    /// the library to the network.
    init(typed: String, user: String) throws {
        let text = typed.trimmingCharacters(in: .whitespaces)
        let address = text.contains("://") ? text : "https://" + text
        guard let parts = URLComponents(string: address), let scheme = parts.scheme?.lowercased(), let host = parts.host, !host.isEmpty,
              ["http", "https"].contains(scheme), parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil else {
            throw APIError(message: String(localized: "This is not the address of a server."))
        }
        if scheme == "http", !Self.isThisComputer(host) {
            throw APIError(message: String(localized: "Use https://. With HTTP, the password and what you read would go unencrypted over the network."))
        }
        url = address.hasSuffix("/") ? String(address.dropLast()) : address
        self.user = user.trimmingCharacters(in: .whitespaces)
    }

    static func isThisComputer(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: ["[", "]"])
        var address = in_addr()
        return host == "localhost" || host == "::1" || inet_pton(AF_INET, host, &address) == 1 && UInt32(bigEndian: address.s_addr) >> 24 == 127
    }

    // MARK: Password

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "Traçô: \(url)", kSecAttrAccount: user]
    }

    // The Keychain may be slow, or ask the person: never in the main actor.

    @concurrent func password() async throws -> String {
        if user.isEmpty { return "" }
        var data: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &data)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = data as? Data else { throw Self.error(status) }
        return String(decoding: data, as: UTF8.self)
    }

    /// In place of the one that is there, which stays if this one is refused.
    @concurrent func setPassword(_ password: String) async throws {
        if user.isEmpty { return }
        let value = [kSecValueData: Data(password.utf8)]
        var status = SecItemUpdate(item as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(item.merging(value) { $1 } as CFDictionary, nil) }
        if status != errSecSuccess { throw Self.error(status) }
    }

    @concurrent func deletePassword() async throws {
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound { throw Self.error(status) }
    }

    private static func error(_ status: OSStatus) -> APIError {
        APIError(message: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain: \(status)")
    }
}

/// What is typed in the settings to use another server. The password that was saved is of one address and
/// user: it leaves the field when they change, so that it is never sent to another server by itself.
struct ServerForm {
    var isOther: Bool
    var url: String { didSet { matchPassword() } }
    var user: String { didSet { matchPassword() } }
    var password = ""
    private var saved = ""
    private let address: ServerAddress?

    init(_ address: ServerAddress?) {
        self.address = address
        (isOther, url, user) = (address != nil, address?.url ?? "", address?.user ?? "")
    }

    var isChanged: Bool {
        guard isOther else { return address != nil }
        return url != address?.url || user != address?.user || password != saved
    }

    /// The password of the address in use, which may come after something was typed.
    mutating func show(saved: String) {
        self.saved = saved
        matchPassword()
    }

    private mutating func matchPassword() {
        if let address, (try? ServerAddress(typed: url, user: user)) == address {
            if password.isEmpty { password = saved }
        } else if password == saved { password = "" }
    }
}
