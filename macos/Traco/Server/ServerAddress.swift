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

/// What is typed in the settings to use another server. A password, saved or typed, is of the address and user it
/// was given for: it leaves the field when they change, so that it is never sent to another server by itself.
struct ServerForm: Identifiable {
    let id = UUID()
    var isOther: Bool
    var url: String { didSet { matchPassword() } }
    var user: String { didSet { matchPassword() } }
    var password = ""
    /// Nil until the Keychain answers, and if it fails.
    private var saved: String?
    /// In use.
    private let address: ServerAddress?
    /// What the password in the field is for.
    private var destination: ServerAddress?

    init(_ address: ServerAddress?) {
        (self.address, destination) = (address, address)
        (isOther, url, user) = (address != nil, address?.url ?? "", address?.user ?? "")
    }

    private var typed: ServerAddress? { try? ServerAddress(typed: url, user: user) }

    /// A password still not known is not a change: applying it would erase the one in the Keychain.
    var isChanged: Bool {
        guard isOther else { return address != nil }
        guard let address, typed == address else { return true }
        return password != saved ?? ""
    }

    /// The password of the address in use, which may come after something was typed, or after this form gave its
    /// place to another one.
    mutating func show(saved: String, askedBy form: ServerForm.ID) {
        guard form == id else { return }
        self.saved = saved
        if password.isEmpty, typed == address { password = saved }
    }

    private mutating func matchPassword() {
        let typed = typed
        // The same one, written in another way.
        if typed == destination { return }
        destination = typed
        password = typed == address ? saved ?? "" : ""
    }
}
