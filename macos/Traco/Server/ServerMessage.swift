import Foundation

/// The reason of an error of the server. The ones of a source arrive as the Kotlin exception with its
/// stack trace, and the real reason is usually in an inner cause, not in the first line.
enum ServerMessage {
    static func describe(_ message: String) -> String {
        func has(_ texts: String...) -> Bool { texts.contains(where: message.contains) }
        if has("Network is unreachable", "No address associated with hostname") { return String(localized: "no internet connection") }
        if has("UnknownHostException", "Name or service not known", "Unable to resolve host", "nodename nor servname") {
            return String(localized: "site address not found (DNS): it may be down or have moved")
        }
        if has("SocketTimeoutException", "timed out", "timeout") { return String(localized: "the site took too long to respond") }
        if has("ConnectException", "Connection refused", "Failed to connect", "No route to host") {
            return String(localized: "could not connect to the site")
        }
        if has("SSLHandshakeException", "SSLPeerUnverifiedException", "CertPathValidatorException") {
            return String(localized: "the site has a security certificate (SSL) error")
        }
        if has("Cloudflare", "cloudflare") { return String(localized: "blocked by the site's Cloudflare protection") }
        if let code = message.firstMatch(of: /HTTP error (\d{3})/).flatMap({ Int($0.1) }) { return describe(code) }
        return firstLine(message)
    }

    private static func describe(_ code: Int) -> String {
        switch code {
        case 403: String(localized: "the site denied access (HTTP 403)")
        case 404: String(localized: "page not found on the site (HTTP 404)")
        case 429: String(localized: "too many requests; try again later (HTTP 429)")
        case 500...599: String(localized: "the site is having problems (HTTP \(String(code)))")
        default: String(localized: "the site returned an error (HTTP \(String(code)))")
        }
    }

    /// Without the prefix of GraphQL or the class of the exception ("java.io.IOException: ").
    private static func firstLine(_ message: String) -> String {
        var line = message.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? message
        if let prefix = line.range(of: ") : ") { line = String(line[prefix.upperBound...]) }
        if let colon = line.range(of: ": "), line[..<colon.lowerBound].contains("."), !line[..<colon.lowerBound].contains(" ") {
            line = String(line[colon.upperBound...])
        }
        return line.count > 160 ? line.prefix(160) + "…" : line
    }
}
