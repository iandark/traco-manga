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
        Settings {
            Form {
                Picker("Theme", selection: $theme) { ForEach(Theme.allCases, id: \.self) { Text($0.name) } }
            }
            .formStyle(.grouped)
            .frame(width: 380)
            .fixedSize()
        }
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
    func applicationWillTerminate(_ notification: Notification) { model.close() }
}

struct MainView: View {
    let model: AppModel

    var body: some View {
        Group {
            switch model.screen {
            case .start:
                ContentUnavailableView {
                    Label("Open a comic", systemImage: "book")
                } description: {
                    Text("Drop here a CBZ, CBR, CB7, CBT, PDF, image or folder of images.")
                } actions: {
                    Button("Open…", action: model.chooseFile).buttonStyle(.borderedProminent)
                }
            case .opening(let name):
                VStack(spacing: 12) {
                    ProgressView("Opening file…")
                    Text(verbatim: name).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel, action: model.close).keyboardShortcut(.cancelAction)
                }
            case .reading(let reader):
                // A book opened over another one is another view.
                ReaderView(reader: reader, close: model.close).id(ObjectIdentifier(reader))
            case .failed(let url, let reason):
                ContentUnavailableView {
                    Label("Could not open the file", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(verbatim: "\(url.lastPathComponent)\n\(reason)")
                } actions: {
                    Button("Try again") { model.open(url) }.buttonStyle(.borderedProminent)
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
        CommandGroup(before: .toolbar) {
            if let reader = model.reader {
                ReaderMenu(reader: reader)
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
