import Foundation
import IOSurface

/// What the app asks of the decoder service. Each connection has at most one open document, whose
/// requests are answered in order. A reply has 0, or the code of a `DecoderError`.
@objc protocol DecoderProtocol {
    /// Extracts the images of an archive. The reply has an identifier, to open it again with
    /// `resumeArchive` if the service stops, and the number of pages.
    func openArchive(_ file: FileHandle, reply: @escaping @Sendable (String, Int, Int) -> Void)
    func resumeArchive(_ identifier: String, reply: @escaping @Sendable (Int) -> Void)
    func openPDF(_ file: FileHandle, reply: @escaping @Sendable (Int, Int) -> Void)
    /// A page of the open document.
    func page(_ index: Int, reply: @escaping @Sendable (IOSurface?, Int) -> Void)
    /// An image in a file of its own; needs no open document.
    func image(_ file: FileHandle, reply: @escaping @Sendable (IOSurface?, Int) -> Void)
    /// The same, reduced until it only just covers this size in pixels.
    func cover(_ file: FileHandle, width: Int, height: Int, reply: @escaping @Sendable (IOSurface?, Int) -> Void)
    /// Deletes what was extracted by services that did not end well. Only for
    /// before the first archive is opened: it would delete that one too.
    func deleteLeftovers(reply: @escaping @Sendable (Int) -> Void)
}

let decoderServiceName = "dev.pages.traco-manga.Traco.Decoder"

enum DecoderError: Int, Error {
    case damaged = 1
    case password
    /// The document has no page with that number, or the page has no size.
    case noPage
    /// The archive has no images.
    case empty
    case unrecognizedFormat
    case tooManyImages
    case tooManyEntries
    case tooLargeExtracted
    /// The file is larger, or has more pages, than can be opened.
    case tooBig
    /// The service could not limit its own memory, so it decodes nothing.
    case unprotected
    case cannotWrite
    case cancelled
    /// The service does not have the document: it stopped, and another one took its place.
    case notOpen
    /// The service stopped in the middle of the request, most likely for lack of memory.
    case stopped
    case tooSlow
}

/// Limits of a decoded page, in pixels. Larger ones are scaled down.
let maxPageWidth = 1800, maxPageHeight = 16000
/// Longest time that one page may take. The service ends itself then.
let pageTimeout = 20.0
