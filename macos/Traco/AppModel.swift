import AppKit
import UniformTypeIdentifiers

/// What the window shows.
@MainActor @Observable final class AppModel {
    enum Screen {
        case start
        case opening(String)
        case reading(Reader)
        case failed(URL, String)
    }

    private(set) var screen = Screen.start
    private(set) var recent: [URL]
    private let preferences: Preferences
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// The open file, whose access lasts while it is open: the images of a folder are read as needed.
    @ObservationIgnored private var accessed: URL?

    init(preferences: Preferences = Preferences(defaults: .standard)) {
        self.preferences = preferences
        recent = NSDocumentController.shared.recentDocumentURLs
    }

    var reader: Reader? { if case .reading(let reader) = screen { reader } else { nil } }

    func open(_ url: URL) {
        close()
        if url.startAccessingSecurityScopedResource() { accessed = url }
        screen = .opening(url.lastPathComponent)
        let close = { [weak self] () -> Void in self?.close() }
        opening = Task {
            do {
                let book = try await Book.open(url)
                if Task.isCancelled { return book.close() }
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                recent = NSDocumentController.shared.recentDocumentURLs
                screen = .reading(Reader(book: book, path: url.path, preferences: preferences, close: close))
            } catch {
                if Task.isCancelled { return }
                screen = .failed(url, (error as? DecoderError)?.text ?? error.localizedDescription)
            }
        }
    }

    /// Back to the start, also in the middle of opening.
    func close() {
        opening?.cancel()
        reader?.end()
        accessed?.stopAccessingSecurityScopedResource()
        accessed = nil
        screen = .start
    }

    func clearRecent() {
        NSDocumentController.shared.clearRecentDocuments(nil)
        recent = []
    }

    /// Files and folders in the same panel, which does not need two commands as in Linux.
    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowedContentTypes = (Self.archiveExtensions + PageNames.imageExtensions).compactMap { UTType(filenameExtension: $0) }
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url { self?.open(url) }
        }
    }

    private static let archiveExtensions = ["cbz", "zip", "cbr", "rar", "cb7", "7z", "cbt", "tar", "pdf"]
}
