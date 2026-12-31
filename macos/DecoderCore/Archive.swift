import Foundation

/// Extraction of the images of a comic: the rules of linux/src/book.rs. Everything is extracted at once
/// because, in solid formats such as RAR and 7z, a page needs the previous ones.
enum Archive {
    /// How much an archive may extract. A small file can expand to a huge one or hold millions of
    /// entries; these bound the disk and time used, far above any real comic.
    struct Limits {
        var images = 20_000
        var imageBytes = 256 << 20
        var totalBytes = 8 << 30
        /// Entries examined, images or not: walking millions of empty entries takes time too.
        var entries = 100_000
    }

    /// Extracts the images to `folder`, with sequential names (the original name never becomes a
    /// path on disk), and returns those names in reading order. On error the caller deletes `folder`.
    static func extract(_ file: Int32, to folder: URL, limits: Limits = Limits(), isCancelled: () -> Bool) throws -> [String] {
        guard let archive = archive_read_new() else { throw DecoderError.stopped }
        defer { archive_read_free(archive) }
        // Only the formats of comics: each reader is code exposed to files from outside.
        archive_read_support_format_zip(archive)
        archive_read_support_format_rar(archive)
        archive_read_support_format_rar5(archive)
        archive_read_support_format_7zip(archive)
        archive_read_support_format_tar(archive)
        archive_read_support_filter_gzip(archive)
        archive_read_support_filter_bzip2(archive)
        archive_read_support_filter_xz(archive)
        guard lseek(file, 0, SEEK_SET) == 0, archive_read_open_fd(archive, file, 1 << 16) == ARCHIVE_OK else {
            throw DecoderError.unrecognizedFormat
        }

        var pages: [(entry: String, name: String)] = []
        var entries = 0, totalBytes = 0
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            if isCancelled() { throw DecoderError.cancelled }
            var next: OpaquePointer?
            let result = archive_read_next_header(archive, &next)
            if result == ARCHIVE_EOF { break }
            guard result == ARCHIVE_OK || result == ARCHIVE_WARN, let entry = next else {
                throw entries == 0 ? DecoderError.unrecognizedFormat : .damaged
            }
            entries += 1
            if entries > limits.entries { throw DecoderError.tooManyEntries }
            let path = name(of: entry)
            guard archive_entry_filetype(entry) == S_IFREG, PageNames.isPage(path) else { continue }
            if archive_entry_is_encrypted(entry) != 0 { throw DecoderError.password }
            if pages.count == limits.images { throw DecoderError.tooManyImages }

            let name = String(format: "%05d", pages.count)
            guard let output = try? newFile(folder.appending(component: name)) else { throw DecoderError.cannotWrite }
            defer { try? output.close() }
            var imageBytes = 0
            while true {
                if isCancelled() { throw DecoderError.cancelled }
                let count = archive_read_data(archive, &buffer, buffer.count)
                if count == 0 { break }
                guard count > 0 else { throw DecoderError.damaged }
                imageBytes += count
                totalBytes += count
                if imageBytes > limits.imageBytes || totalBytes > limits.totalBytes { throw DecoderError.tooLargeExtracted }
                do { try output.write(contentsOf: buffer[..<count]) } catch { throw DecoderError.cannotWrite }
            }
            pages.append((path, name))
        }
        if pages.isEmpty { throw DecoderError.empty }
        return pages.sorted { PageNames.inOrder($0.entry, $1.entry) }.map(\.name)
    }

    private static func name(of entry: OpaquePointer) -> String {
        // The second is for names in an encoding that the archive does not tell.
        guard let name = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry) else { return "" }
        return String(cString: name)
    }

    private static func newFile(_ url: URL) throws -> FileHandle {
        try Data().write(to: url, options: .withoutOverwriting)
        return try FileHandle(forWritingTo: url)
    }
}
