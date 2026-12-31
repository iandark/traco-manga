import Foundation

/// Which files are pages, and in what order: the rules of linux/src/book.rs.
enum PageNames {
    static let imageExtensions: Set = ["jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff"]

    static func isPage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased()) && !isHidden(path)
    }

    /// Common junk in archives: macOS metadata and hidden files.
    static func isHidden(_ path: String) -> Bool {
        // "." and ".." are just path (entries like "./p1.jpg" are common in TAR and 7z).
        path.split(separator: "/").contains { ($0.hasPrefix(".") && $0 != "." && $0 != "..") || $0 == "__MACOSX" }
    }

    /// Natural order ("2.jpg" before "10.jpg"), case-insensitive.
    static func inOrder(_ a: String, _ b: String) -> Bool {
        compare(a, b) == .orderedAscending
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        var a = Substring(a).unicodeScalars, b = Substring(b).unicodeScalars
        while let x = a.first, let y = b.first {
            if isDigit(x), isDigit(y) {
                let first = takeNumber(&a), second = takeNumber(&b)
                if first.count != second.count { return first.count < second.count ? .orderedAscending : .orderedDescending }
                if first != second { return first.lexicographicallyPrecedes(second) ? .orderedAscending : .orderedDescending }
            } else {
                let first = x.properties.lowercaseMapping.unicodeScalars, second = y.properties.lowercaseMapping.unicodeScalars
                if !first.elementsEqual(second) {
                    return first.lexicographicallyPrecedes(second) ? .orderedAscending : .orderedDescending
                }
                a.removeFirst()
                b.removeFirst()
            }
        }
        if a.isEmpty == b.isEmpty { return .orderedSame }
        return a.isEmpty ? .orderedAscending : .orderedDescending
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool { ("0"..."9").contains(scalar) }

    /// Takes the digits at the start, and returns them without the zeros on the left.
    private static func takeNumber(_ text: inout Substring.UnicodeScalarView) -> [Unicode.Scalar] {
        let digits = text.prefix(while: isDigit)
        text = text[digits.endIndex...]
        return Array(digits.drop { $0 == "0" })
    }
}
