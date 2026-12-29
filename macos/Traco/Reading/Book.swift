import Foundation
import IOSurface

/// What is open in the reader: an archive, a PDF, a folder of images, a single image or a chapter of the server.
struct Book: Sendable {
    private enum Source {
        case document
        case images([URL])
        case chapter(API, [String], Turnstile)
    }

    let title: String
    let pageCount: Int
    /// First page to show: the chosen one when a single image is opened.
    let start: Int
    private let source: Source
    private let decoder: DecoderClient

    /// A chapter, whose pages the server gives one by one.
    @MainActor static func chapter(_ title: String, pages: [String], from api: API) -> Book {
        Book(title: title, pageCount: pages.count, start: 0, source: .chapter(api, pages, Turnstile(3)), decoder: DecoderClient())
    }

    static func open(_ url: URL) async throws -> Book {
        let decoder = DecoderClient()
        let title = url.deletingPathExtension().lastPathComponent
        if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
            let images = try images(in: url)
            if images.isEmpty { throw DecoderError.empty }
            return Book(title: url.lastPathComponent, pageCount: images.count, start: 0, source: .images(images), decoder: decoder)
        }
        if PageNames.imageExtensions.contains(url.pathExtension.lowercased()) {
            // Opens its folder at that image. In the sandbox, the folder can only be read if the
            // person gave access to it; without it, only the image is shown.
            let images = (try? images(in: url.deletingLastPathComponent())) ?? []
            let start = images.firstIndex { $0.lastPathComponent == url.lastPathComponent }
            return Book(title: title, pageCount: start == nil ? 1 : images.count, start: start ?? 0,
                        source: .images(start == nil ? [url] : images), decoder: decoder)
        }
        let file = try FileHandle(forReadingFrom: url)
        // Any file that is not a PDF is taken as an archive, whose format comes from its contents: a
        // .cbr that is really a ZIP, which is common, opens normally.
        let isPDF = url.pathExtension.lowercased() == "pdf"
        // Closing is what stops an extraction under way.
        let count = try await withTaskCancellationHandler {
            isPDF ? try await decoder.openPDF(file) : try await decoder.openArchive(file)
        } onCancel: { decoder.close() }
        return Book(title: title, pageCount: count, start: 0, source: .document, decoder: decoder)
    }

    func page(_ index: Int) async throws -> IOSurface {
        switch source {
        case .document: return try await decoder.page(index)
        case .images(let images):
            guard images.indices.contains(index) else { throw DecoderError.noPage }
            return try await decoder.image(FileHandle(forReadingFrom: images[index]))
        case .chapter(let api, let pages, let turnstile):
            guard pages.indices.contains(index) else { throw DecoderError.noPage }
            return try await decoder.image(turnstile.file(pages[index], api))
        }
    }

    func close() { decoder.close() }

    private static func images(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey])
            .filter { PageNames.isPage($0.lastPathComponent) && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .sorted { PageNames.inOrder($0.lastPathComponent, $1.lastPathComponent) }
    }
}
