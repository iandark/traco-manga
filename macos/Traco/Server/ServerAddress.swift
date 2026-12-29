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

    func password() throws -> String {
        if user.isEmpty { return "" }
        var data: CFTypeRef?
        let status = SecItemCopyMatching(item.merging([kSecReturnData: true]) { $1 } as CFDictionary, &data)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = data as? Data else { throw Self.error(status) }
        return String(decoding: data, as: UTF8.self)
    }

    func setPassword(_ password: String) throws {
        deletePassword()
        if user.isEmpty { return }
        let status = SecItemAdd(item.merging([kSecValueData: Data(password.utf8)]) { $1 } as CFDictionary, nil)
        if status != errSecSuccess { throw Self.error(status) }
    }

    func deletePassword() { SecItemDelete(item as CFDictionary) }

    private static func error(_ status: OSStatus) -> APIError {
        APIError(message: SecCopyErrorMessageString(status, nil) as String? ?? "Keychain: \(status)")
    }
}
