import SwiftUI

@main
struct TracoApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @AppStorage(Preferences.themeKey) private var theme = Preferences.initialTheme

    var body: some Scene {
        Window("Traçô", id: "main") {
            MainView(model: delegate.model)
                .frame(minWidth: 480, minHeight: 360)
                .onChange(of: theme, initial: true) { NSApp.appearance = theme.appearance }
        }
        .defaultSize(width: 1280, height: 820)
        .windowStyle(.hiddenTitleBar)
        .commands { AppCommands(model: delegate.model) }
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    override init() {
        super.init()
        model.server.isOnHold = true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        _ = DecoderClient.leftoversDeleted
        // The file that the app was opened with, if any, has arrived before this.
        model.launched()
    }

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
    @AppStorage(Palette.key) private var palette = Palette.Name.system

    var body: some View {
        let palette = model.isBrowsing ? palette.colors : palette.colors.forReader
        Group {
            switch model.screen {
            case .browsing: BrowserView(model: model)
            case .opening(let name, let isChapter):
                VStack(spacing: 14) {
                    ProgressView()
                    Text(isChapter ? "Loading chapter…" : "Opening file…").font(.strong)
                    Text(verbatim: name).foregroundStyle(.secondary)
                    Button("Cancel", role: .cancel, action: model.close).buttonStyle(PillButton(isSmall: true)).keyboardShortcut(.cancelAction)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background { MovingBackground() }
            case .reading(let reader):
                // A book opened over another one is another view.
                ReaderView(reader: reader, close: model.close).id(ObjectIdentifier(reader))
            case .failed(let failure):
                StatusPage(Text(failure.isChapter ? "Could not open the chapter" : "Could not open the file"), icon: "exclamationmark.triangle",
                           Text(verbatim: "\(failure.name)\n\(failure.reason)")) {
                    Button("Try again", action: failure.retry).buttonStyle(PillButton(kind: .main))
                    Button("Close", action: model.close).buttonStyle(PillButton()).keyboardShortcut(.cancelAction)
                }
                .background { MovingBackground() }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Color(nsColor: palette.window) }
        .background { WindowChrome(title: model.reader?.title ?? "Traçô", background: palette.window, showsButtons: model.reader?.barShown ?? true) }
        .themed(palette)
        // Over the pages, whatever the style.
        .environment(\.colorScheme, model.isBrowsing ? colorScheme : .dark)
        .contentShape(.rect)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            model.open(url)
            return true
        }
        // The last one: what is before it would take clicks only below the title bar.
        .ignoresSafeArea(edges: .top)
    }

    @Environment(\.colorScheme) private var colorScheme
}

/// The top of a screen without a header moves the window too.
private struct MovingBackground: View {
    var body: some View { VStack(spacing: 0) { WindowHandle().frame(height: headerHeight); Spacer() } }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { model.section = .settings }.keyboardShortcut(",").disabled(!model.isBrowsing)
        }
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
            Button("Find", action: model.find).keyboardShortcut("f").disabled(!model.isBrowsing || model.section == .files)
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
        case .system: "Follow system"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}
