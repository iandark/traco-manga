import SwiftUI

@main
struct TracoApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Preferences.themeKey) private var theme = Theme.system

    var body: some Scene {
        Window("Traçô", id: "main") {
            MainView(model: delegate.model)
                .frame(minWidth: 480, minHeight: 360)
                .onChange(of: theme, initial: true) { NSApp.appearance = theme.appearance }
        }
        .defaultSize(width: 1280, height: 820)
        .commands { AppCommands(model: delegate.model) }
        Settings { SettingsView(model: delegate.model) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) { _ = DecoderClient.leftoversDeleted }

    /// From the Finder, the Dock or `open`. One at a time, as in Linux: the first.
    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first(where: \.isFileURL) { model.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// The last page read must get to the server before it ends.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model.close()
        guard model.server.hasWork else { return .terminateNow }
        Task {
            await model.server.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

struct MainView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.screen {
            case .browsing: BrowserView(model: model)
            case .opening(let name, let isChapter):
                VStack(spacing: 12) {
                    ProgressView(isChapter ? "Loading chapter…" : "Opening file…")
                    Text(verbatim: name).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel, action: model.close).keyboardShortcut(.cancelAction)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .reading(let reader):
                // A book opened over another one is another view.
                ReaderView(reader: reader, close: model.close).id(ObjectIdentifier(reader))
            case .failed(let failure):
                ContentUnavailableView {
                    Label(failure.isChapter ? "Could not open the chapter" : "Could not open the file", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: "\(failure.name)\n\(failure.reason)")
                } actions: {
                    Button("Try again", action: failure.retry).buttonStyle(.borderedProminent)
                    Button("Close", action: model.close).keyboardShortcut(.cancelAction)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            model.open(url)
            return true
        }
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…", action: model.chooseFile).keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(model.recent, id: \.self) { url in
                    Button { model.open(url) } label: { Text(verbatim: url.lastPathComponent) }
                }
                Divider()
                Button("Clear Menu", action: model.clearRecent).disabled(model.recent.isEmpty)
            }
        }
        CommandGroup(after: .textEditing) {
            Button("Find") {
                model.section = .library
                model.libraryPath = []
                model.library.isSearching = true
            }
            .keyboardShortcut("f").disabled(!model.isBrowsing || model.library.content.mangas.isEmpty)
        }
        CommandGroup(before: .toolbar) {
            if let reader = model.reader {
                ReaderMenu(reader: reader)
                Divider()
            } else {
                Picker("Section", selection: Binding { model.section } set: { model.section = $0 }) {
                    ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { index, section in
                        Text(section.name).keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
                    }
                }
                .pickerStyle(.inline)
                Button("Reload", action: model.refresh).keyboardShortcut("r")
                Divider()
            }
        }
        CommandMenu("Go") {
            Group {
                Button("Next page") { model.reader?.next() }
                Button("Previous page") { model.reader?.previous() }
                Divider()
                Button("First page") { model.reader?.go(to: 0) }
                Button("Last page") { model.reader?.go(to: .max) }
            }
            .disabled(model.reader == nil)
            Divider()
            Group {
                Button("Next chapter") { model.reader?.nextChapter() }
                Button("Previous chapter") { model.reader?.previousChapter() }
            }
            .disabled(model.reader?.chapter == nil)
        }
    }
}

extension Theme {
    var name: LocalizedStringKey {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}
