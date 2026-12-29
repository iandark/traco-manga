import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// One page, as in Linux. The ones of the app need no server, and do not start it.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        Page(model, Text("Settings")) {
            ScrollView {
                VStack(spacing: 24) {
                    Appearance()
                    ServerChoice(model: model)
                    switch model.server.state {
                    case .ready:
                        LibrarySettings(settings: model.serverSettings)
                        if let api = model.server.api { TrackingSettings(api: api, notices: model.notices) }
                        BackupSettings(backup: model.backup)
                    case .stopped:
                        Box {
                            Row("Library, downloads, tracking and backup", "These settings are kept by the server.") {
                                Button("Start the server", action: model.server.start).buttonStyle(PillButton(kind: .main, isSmall: true))
                            }
                        }
                    case .starting(let status, _):
                        Box { Row(Text(verbatim: status)) { ProgressView().controlSize(.small) } }
                    case .stopping:
                        ProgressView().controlSize(.small)
                    case .failed(let title, let reason):
                        Box {
                            Row(Text(verbatim: title), Text(verbatim: reason)) {
                                Button("Try again", action: model.server.start).buttonStyle(PillButton(kind: .main, isSmall: true))
                            }
                        }
                    }
                    BoxGroup("About") {
                        Row(Text(verbatim: "Traçô"), Text(verbatim: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")) {}
                        if !model.serverSettings.version.isEmpty { Row(Text(verbatim: "Suwayomi-Server"), Text(verbatim: model.serverSettings.version)) {} }
                    }
                }
                .clamped(600)
                .padding(.vertical, 24)
            }
        }
    }
}

private struct Appearance: View {
    @AppStorage(Preferences.themeKey) private var theme = Preferences.initialTheme
    @AppStorage(Palette.key) private var palette = Palette.Name.system

    var body: some View {
        BoxGroup("Appearance") {
            PickerRow("Style", "Light or dark", value: $theme) { ForEach(Theme.allCases, id: \.self) { Text($0.name) } }
            PickerRow("Theme", "Interface colors, in the current style's variant", value: $palette) {
                ForEach(Palette.Name.allCases, id: \.self) { Text($0.title) }
            }
        }
    }
}

/// Where the library is.
private struct ServerChoice: View {
    let model: AppModel
    @State private var isOther = false
    @State private var url = ""
    @State private var user = ""
    @State private var password = ""
    @State private var saved = ""
    @State private var failure: String?
    @State private var isApplying = false

    var body: some View {
        BoxGroup("Server") {
            PickerRow("Library from", value: $isOther) {
                Text("This Mac").tag(false)
                Text("Another Suwayomi server").tag(true)
            }
            if isOther {
                FieldRow(name: "Address", text: $url, prompt: "https://")
                FieldRow(name: "User", text: $user)
                FieldRow(name: "Password", text: $password, isSecret: true)
            } else if let folder = model.server.dataFolder {
                ActionRow("Data folder", "Show in Finder", icon: "folder") { NSWorkspace.shared.open(folder) }
            }
            if failure != nil { FailureText(failure: failure).modifier(RowSpace()) }
            if isOther || model.server.address != nil {
                Button("Use this server", action: apply).buttonStyle(PillButton(kind: .main, isSmall: true)).disabled(isApplying || !isChanged)
                    .frame(maxWidth: .infinity, alignment: .trailing).modifier(RowSpace())
            }
        }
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
        Group {
            switch settings.loading {
            case .never, .loading: ProgressView().controlSize(.small)
            case .failed(let reason): Box { Row(Text("Could not load"), Text(verbatim: reason)) { Button("Try again") { Task { await settings.load() } }.buttonStyle(PillButton(isSmall: true)) } }
            case .loaded: if let values = settings.values { groups(values) }
            }
        }
        .task { await settings.load() }
    }

    @ViewBuilder private func groups(_ values: ServerSettings) -> some View {
        BoxGroup("Library update", "These apply to the refresh button and to the automatic update.") {
            toggle("Skip manga with unread chapters", "Does not check for new chapters while there are some left to read", \.excludeUnreadChapters, "excludeUnreadChapters")
            toggle("Skip manga you haven't started", "Manga of which you have not read any chapter yet", \.excludeNotStarted, "excludeNotStarted")
            toggle("Skip completed manga", "Titles with “Completed” status on the source", \.excludeCompleted, "excludeCompleted")
            PickerRow("Automatic update", value: Binding {
                // The nearest, if it was changed elsewhere.
                Self.intervals.map(\.hours).min { abs($0 - values.globalUpdateInterval) < abs($1 - values.globalUpdateInterval) } ?? 0
            } set: { settings.set(\.globalUpdateInterval, "globalUpdateInterval", $0) }) {
                ForEach(Self.intervals, id: \.hours) { Text($0.name).tag($0.hours) }
            }
            toggle("Update covers and details", "Along with the chapters (slower)", \.updateMangas, "updateMangas")
        }
        BoxGroup("Downloads") {
            toggle("Download new chapters", "When an update finds new chapters", \.autoDownloadNewChapters, "autoDownloadNewChapters")
            toggle("Save as CBZ", "One file per chapter instead of a folder of images", \.downloadAsCbz, "downloadAsCbz")
        }
        FailureText(failure: settings.failure)
    }

    private func toggle(_ title: LocalizedStringKey, _ subtitle: LocalizedStringKey, _ path: WritableKeyPath<ServerSettings, Bool>, _ key: String) -> some View {
        SwitchRow(title, subtitle, isOn: Binding { settings.values?[keyPath: path] ?? false } set: { settings.set(path, key, $0) })
    }
}

private struct BackupSettings: View {
    let backup: BackupModel

    var body: some View {
        BoxGroup("Backup") {
            ActionRow("Restore backup", "A .tachibk file from Mihon, Tachiyomi or Suwayomi", icon: "folder") { Task { await backup.start() } }.disabled(backup.isBusy)
            switch backup.state {
            case .restoring(let step, let fraction):
                VStack(alignment: .leading) {
                    Text(verbatim: step).font(.small)
                    if let fraction { ProgressView(value: fraction) } else { ProgressView().progressViewStyle(.linear) }
                }
                .modifier(RowSpace())
            case .checking: ProgressView().controlSize(.small).modifier(RowSpace())
            default: EmptyView()
            }
            ActionRow("Create backup", "Library, categories, progress, history and tracking", icon: "square.and.arrow.down") {
                if let url = BackupPanels.save() { Task { await backup.create(at: url) } }
            }
            .disabled(backup.isCreating)
        }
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
