import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    let model: AppModel
    @AppStorage(Palette.key) private var palette = Palette.Name.system

    var body: some View {
        TabView {
            Tab("General", systemImage: "gearshape") { GeneralSettings(model: model).frame(height: 420) }
            Tab("Library", systemImage: "books.vertical") {
                ServerGate(model.server) { LibrarySettings(settings: model.serverSettings) }.frame(height: 560)
            }
            Tab("Tracking", systemImage: "arrow.triangle.2.circlepath") {
                ServerGate(model.server) { if let api = model.server.api { TrackingSettings(api: api, notices: model.notices) } }.frame(height: 480)
            }
            Tab("Backup", systemImage: "externaldrive") {
                ServerGate(model.server) { BackupSettings(backup: model.backup) }.frame(height: 260)
            }
        }
        .frame(width: 500)
        .overlay(alignment: .bottom) { NoticeView(notices: model.notices).padding() }
        .tint(palette.colors?.accent)
    }
}

private struct GeneralSettings: View {
    let model: AppModel
    @AppStorage(Preferences.themeKey) private var theme = Theme.system
    @AppStorage(Palette.key) private var palette = Palette.Name.system
    @State private var isOther = false
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var saved = ""
    @State private var failure: String?
    @State private var isApplying = false

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Style", selection: $theme) { ForEach(Theme.allCases, id: \.self) { Text($0.name) } }
                Picker("Theme", selection: $palette) { ForEach(Palette.Name.allCases, id: \.self) { Text($0.title) } }
            }
            Section("Server") {
                Picker("Library from", selection: $isOther) {
                    Text("This Mac").tag(false)
                    Text("Another Suwayomi server").tag(true)
                }
                .pickerStyle(.radioGroup)
                if isOther {
                    TextField("Address", text: $url, prompt: Text(verbatim: "https://"))
                    TextField("User", text: $user)
                    SecureField("Password", text: $password)
                } else if let folder = model.server.dataFolder {
                    LabeledContent("Data folder") { Button("Show in Finder") { NSWorkspace.shared.open(folder) } }
                }
                FailureText(failure: failure)
                if isOther || model.server.address != nil {
                    Button("Use this server", action: apply).disabled(isApplying || !isChanged)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear(perform: show)
    }

    private var isChanged: Bool {
        guard isOther else { return model.server.address != nil }
        return url != model.server.address?.url || user != model.server.address?.user || password != saved
    }

    private func show() {
        let address = model.server.address
        (isOther, url, user) = (address != nil, address?.url ?? "", address?.user ?? "")
        do { saved = try address?.password() ?? "" } catch { failure = error.localizedDescription }
        password = saved
    }

    /// Only when asked: changing it stops the server and leaves what is being read there.
    private func apply() {
        failure = nil
        do {
            let old = model.server.address
            let address = isOther ? try ServerAddress(typed: url, user: user) : nil
            try address?.setPassword(password)
            if let old, old != address { old.deletePassword() }
            isApplying = true
            Task {
                await model.use(address)
                isApplying = false
                show()
            }
        } catch { failure = error.localizedDescription }
    }
}

/// How the server updates and downloads.
private struct LibrarySettings: View {
    let settings: ServerSettingsModel

    /// In hours. The server takes none below 6.
    private static let intervals: [(hours: Double, name: LocalizedStringKey)] = [
        (0, "Off"), (6, "Every 6 hours"), (12, "Every 12 hours"), (24, "Once a day"), (48, "Every 2 days"), (168, "Once a week"),
    ]

    var body: some View {
        LoadedView(loader: settings, load: settings.load) {
            if let values = settings.values { form(values) }
        }
    }

    private func form(_ values: ServerSettings) -> some View {
        Form {
            Section {
                toggle("Skip manga with unread chapters", "Does not check for new chapters while there are some left to read", \.excludeUnreadChapters, "excludeUnreadChapters")
                toggle("Skip manga you haven't started", "Manga of which you have not read any chapter yet", \.excludeNotStarted, "excludeNotStarted")
                toggle("Skip completed manga", "Titles with “Completed” status on the source", \.excludeCompleted, "excludeCompleted")
                Picker("Automatic update", selection: Binding {
                    // The nearest, if it was changed elsewhere.
                    Self.intervals.map(\.hours).min { abs($0 - values.globalUpdateInterval) < abs($1 - values.globalUpdateInterval) } ?? 0
                } set: { settings.set(\.globalUpdateInterval, "globalUpdateInterval", $0) }) {
                    ForEach(Self.intervals, id: \.hours) { Text($0.name).tag($0.hours) }
                }
                toggle("Update covers and details", "Along with the chapters (slower)", \.updateMangas, "updateMangas")
            } header: {
                Text("Library update")
                Text("These apply to the refresh button and to the automatic update.")
            }
            Section("Downloads") {
                toggle("Download new chapters", "When an update finds new chapters", \.autoDownloadNewChapters, "autoDownloadNewChapters")
                toggle("Save as CBZ", "One file per chapter instead of a folder of images", \.downloadAsCbz, "downloadAsCbz")
            }
            Section {
                LabeledContent { Text(verbatim: settings.version) } label: { Text(verbatim: "Suwayomi-Server") }
                FailureText(failure: settings.failure)
            }
        }
        .formStyle(.grouped)
    }

    private func toggle(_ title: LocalizedStringKey, _ subtitle: LocalizedStringKey, _ path: WritableKeyPath<ServerSettings, Bool>, _ key: String) -> some View {
        Toggle(isOn: Binding { settings.values?[keyPath: path] ?? false } set: { settings.set(path, key, $0) }) {
            Text(title)
            Text(subtitle)
        }
        // With two texts, the switch itself is left without a name.
        .accessibilityLabel(Text(title))
    }
}

private struct BackupSettings: View {
    let backup: BackupModel

    var body: some View {
        Form {
            LabeledContent {
                Button("Restore…") { Task { await backup.start() } }.disabled(backup.isBusy)
            } label: {
                Text("Restore backup")
                Text("A .tachibk file from Mihon, Tachiyomi or Suwayomi")
            }
            switch backup.state {
            case .restoring(let step, let fraction):
                if let fraction { ProgressView(value: fraction) { Text(verbatim: step) } } else { ProgressView { Text(verbatim: step) }.progressViewStyle(.linear) }
            case .checking: ProgressView().controlSize(.small)
            default: EmptyView()
            }
            LabeledContent {
                Button("Create…") { if let url = BackupPanels.save() { Task { await backup.create(at: url) } } }.disabled(backup.isCreating)
            } label: {
                Text("Create backup")
                Text("Library, categories, progress, history and tracking")
            }
        }
        .formStyle(.grouped)
        .alert("Restore backup", isPresented: isUnsure) {
            Button("Restore anyway", role: .destructive) { Task { await backup.startAnyway() } }
            Button("Cancel", role: .cancel, action: backup.cancel)
        } message: {
            Text("The end of the previous restore could not be confirmed: it may still be running on the server, and another one now could mix with it. Restore anyway?")
        }
        .alert("Restore backup", isPresented: isReady, presenting: ready) { file in
            Button("Restore") { Task { await backup.restore(file) } }
            Button("Cancel", role: .cancel, action: backup.cancel)
        } message: { Text(verbatim: message($0)) }
    }

    // The buttons change the state.
    private var isUnsure: Binding<Bool> { Binding { if case .unsure = backup.state { true } else { false } } set: { _ in } }
    private var isReady: Binding<Bool> { Binding { ready != nil } set: { _ in } }
    private var ready: BackupModel.Backup? { if case .ready(let file) = backup.state { file } else { nil } }

    private func message(_ file: BackupModel.Backup) -> String {
        var parts = [String(localized: "Restore “\(file.name)”? The backup's manga, categories and progress will be merged with your current library.")]
        if !file.missingSources.isEmpty {
            let names = file.missingSources.joined(separator: ", ")
            parts.append(String(localized: "Sources that are not installed (their manga are added, but only open after you install the extension): \(names)"))
        }
        if !file.missingTrackers.isEmpty {
            parts.append(String(localized: "Tracking services not connected: \(file.missingTrackers.joined(separator: ", "))"))
        }
        return parts.joined(separator: "\n\n")
    }
}

@MainActor enum BackupPanels {
    /// `.proto.gz` is the one of older versions of Tachiyomi.
    static func open() async -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "tachibk"), .gzip].compactMap { $0 }
        return await panel.begin() == .OK ? panel.url : nil
    }

    static func save() -> URL? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "traco_\(Date.now.formatted(.iso8601.year().month().day())).tachibk"
        return panel.runModal() == .OK ? panel.url : nil
    }
}
