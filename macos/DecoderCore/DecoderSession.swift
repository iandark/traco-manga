import Foundation
import IOSurface
import Synchronization

/// One connection to the service and its open document.
///
/// Sendable because the state is only touched in `queue`, which all sessions share: with one request
/// at a time, the limit of memory of the process is the limit of a request.
final class DecoderSession: NSObject, DecoderProtocol, @unchecked Sendable {
    private enum Document {
        case archive(folder: URL, pages: [String])
        case pdf(PDFFile)
    }

    private static let queue = DispatchQueue(label: "decoder", qos: .userInitiated)
    private static let books = FileManager.default.temporaryDirectory.appending(component: "books")
    private static let orderFile = "order"

    private var document: Document?
    private let isClosed = Atomic(false)

    func openArchive(_ file: FileHandle, reply: @escaping @Sendable (String, Int, Int) -> Void) {
        Self.queue.async { [self] in
            close()
            let identifier = UUID().uuidString, folder = Self.books.appending(component: identifier)
            do {
                try Self.creating { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
                let pages = try Protection.limited {
                    try Archive.extract(file.fileDescriptor, to: folder) { isClosed.load(ordering: .relaxed) }
                }
                try Self.creating { try JSONEncoder().encode(pages).write(to: folder.appending(component: Self.orderFile)) }
                document = .archive(folder: folder, pages: pages)
                reply(identifier, pages.count, 0)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                reply("", 0, Self.code(error))
            }
        }
    }

    func resumeArchive(_ identifier: String, reply: @escaping @Sendable (Int) -> Void) {
        Self.queue.async { [self] in
            close()
            // Only an identifier made here: anything else could be a path.
            guard let identifier = UUID(uuidString: identifier)?.uuidString else { return reply(DecoderError.notOpen.rawValue) }
            let folder = Self.books.appending(component: identifier)
            guard let order = try? Data(contentsOf: folder.appending(component: Self.orderFile)),
                  let pages = try? JSONDecoder().decode([String].self, from: order) else { return reply(DecoderError.notOpen.rawValue) }
            document = .archive(folder: folder, pages: pages)
            reply(0)
        }
    }

    func openPDF(_ file: FileHandle, reply: @escaping @Sendable (Int, Int) -> Void) {
        Self.queue.async { [self] in
            close()
            do {
                let pdf = try PDFFile(file)
                document = .pdf(pdf)
                reply(pdf.pageCount, 0)
            } catch {
                reply(0, Self.code(error))
            }
        }
    }

    func page(_ index: Int, reply: @escaping @Sendable (IOSurface?, Int) -> Void) {
        answer(reply) { [self] in
            switch document {
            case nil: throw DecoderError.notOpen
            case .pdf(let pdf): return try pdf.page(index)
            case .archive(let folder, let pages):
                guard pages.indices.contains(index) else { throw DecoderError.noPage }
                let file = try FileHandle(forReadingFrom: folder.appending(component: pages[index]))
                return try Protection.timed { try Pixels.image(file) }
            }
        }
    }

    func image(_ file: FileHandle, reply: @escaping @Sendable (IOSurface?, Int) -> Void) {
        answer(reply) { try Protection.timed { try Pixels.image(file) } }
    }

    func cover(_ file: FileHandle, width: Int, height: Int, reply: @escaping @Sendable (IOSurface?, Int) -> Void) {
        answer(reply) { try Protection.timed { try Pixels.image(file, covering: CGSize(width: width, height: height)) } }
    }

    func deleteLeftovers(reply: @escaping @Sendable (Int) -> Void) {
        Self.queue.async {
            try? FileManager.default.removeItem(at: Self.books)
            reply(0)
        }
    }

    /// The app closed the document or ended: stops an extraction and deletes what was extracted.
    func end() {
        isClosed.store(true, ordering: .relaxed)
        Self.queue.async { self.close() }
    }

    private func close() {
        if case .archive(let folder, _) = document { try? FileManager.default.removeItem(at: folder) }
        document = nil
    }

    private func answer(_ reply: @escaping @Sendable (IOSurface?, Int) -> Void, with page: @escaping @Sendable () throws -> IOSurface) {
        Self.queue.async { [self] in
            if isClosed.load(ordering: .relaxed) { return reply(nil, DecoderError.cancelled.rawValue) }
            do { reply(try autoreleasepool(invoking: page), 0) } catch { reply(nil, Self.code(error)) }
        }
    }

    private static func creating(_ work: () throws -> Void) throws {
        do { try work() } catch { throw DecoderError.cannotWrite }
    }

    private static func code(_ error: any Error) -> Int {
        (error as? DecoderError ?? .damaged).rawValue
    }
}
