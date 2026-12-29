import Foundation
import IOSurface

/// A PDF drawn by hayro, the renderer of the Linux app. Core Graphics is not used because it shows
/// a blank page, without an error, for some malicious files.
final class PDFFile {
    /// Largest file opened: hayro reads the whole file into memory.
    static let maxFile: UInt64 = 2 << 30
    static let maxPages = 100_000
    /// Above this real memory, besides the file, the document is closed after the page and opened
    /// again for the next one, so that what hayro keeps of the pages seen does not grow without bound.
    static let resetFootprint: UInt64 = 384 << 20

    private let file: FileHandle
    private let size: UInt64
    private var pdf: OpaquePointer?
    private(set) var pageCount = 0

    init(_ file: FileHandle) throws {
        self.file = file
        guard let size = try? file.seekToEnd(), size > 0 else { throw DecoderError.damaged }
        self.size = size
        if size > Self.maxFile { throw DecoderError.tooBig }
        pageCount = try Protection.timed(extra: size) { pdf_pages(try open()) }
        if pageCount == 0 { throw DecoderError.damaged }
        if pageCount > Self.maxPages { throw DecoderError.tooBig }
    }

    deinit { close() }

    func page(_ index: Int) throws -> IOSurface {
        guard index >= 0, index < pageCount else { throw DecoderError.noPage }
        defer { if Protection.footprint() > Self.resetFootprint + size { close() } }
        return try Protection.timed(extra: pdf == nil ? size : 0) {
            let pdf = try open()
            var result: Result<IOSurface, any Error> = .failure(DecoderError.noPage)
            _ = withUnsafeMutablePointer(to: &result) { result in
                pdf_render(pdf, index, Float(maxPageWidth), Float(maxPageHeight), result) { context, pixels, width, height in
                    context!.assumingMemoryBound(to: Result<IOSurface, any Error>.self).pointee =
                        Result { try Pixels.rgba(pixels, width: width, height: height) }
                }
            }
            return try result.get()
        }
    }

    private func open() throws -> OpaquePointer {
        if let pdf { return pdf }
        var password = false
        guard let opened = pdf_open(file.fileDescriptor, Int(size), &password) else { throw password ? DecoderError.password : .damaged }
        pdf = opened
        return opened
    }

    private func close() {
        if let pdf { pdf_close(pdf) }
        pdf = nil
    }
}
