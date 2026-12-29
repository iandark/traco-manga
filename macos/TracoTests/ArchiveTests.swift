import Foundation
import Testing

/// The limits of extraction, smaller than the real ones, without the service.
struct ArchiveTests {
    private let limits = Archive.Limits(images: 2, imageBytes: 1000, totalBytes: 1500, entries: 4)

    /// Extracts a TAR with these entries and returns the number of pages.
    private func extract(_ entries: [(String, Int)], isCancelled: () -> Bool = { false }) throws -> Int {
        let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(component: "book")
        try tar(entries).write(to: url)
        let file = try FileHandle(forReadingFrom: url)
        return try Archive.extract(file.fileDescriptor, to: folder, limits: limits, isCancelled: isCancelled).count
    }

    private func tar(_ entries: [(String, Int)]) -> Data {
        var out = Data()
        for (name, size) in entries {
            var header = [UInt8](repeating: 0, count: 512)
            func put(_ text: String, at offset: Int) { header.replaceSubrange(offset..<offset + text.utf8.count, with: text.utf8) }
            put(name, at: 0)
            put("0000644", at: 100)
            put(String(format: "%011o", size), at: 124)
            put("00000000000", at: 136)
            put("0", at: 156)
            put("ustar\0" + "00", at: 257)
            put("        ", at: 148)
            put(String(format: "%06o\0", header.reduce(0) { $0 + Int($1) }), at: 148)
            out += header + [UInt8](repeating: 120, count: size) + [UInt8](repeating: 0, count: (512 - size % 512) % 512)
        }
        return out + Data(count: 1024)
    }

    @Test func withinTheLimits() throws {
        #expect(try extract([("2.jpg", 700), ("1.jpg", 700), ("notes.txt", 5000)]) == 2)
    }

    @Test func beyondTheLimits() {
        #expect(throws: DecoderError.tooManyImages) { try extract([("1.jpg", 10), ("2.jpg", 10), ("3.jpg", 10)]) }
        #expect(throws: DecoderError.tooLargeExtracted) { try extract([("1.jpg", 1001)]) }
        #expect(throws: DecoderError.tooLargeExtracted) { try extract([("1.jpg", 800), ("2.jpg", 800)]) }
        // Entries that are not images count too, and stop the walk.
        #expect(throws: DecoderError.tooManyEntries) { try extract((0..<10).map { ("\($0).txt", 1) }) }
    }

    @Test func cancelledInTheMiddle() {
        var asked = 0
        #expect(throws: DecoderError.cancelled) {
            try extract([("1.jpg", 10), ("2.jpg", 10)]) { asked += 1; return asked > 2 }
        }
    }
}
