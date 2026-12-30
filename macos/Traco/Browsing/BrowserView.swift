import SwiftUI

/// The window outside the reader: the sidebar and what each section shows.
struct BrowserView: View {
    let model: AppModel
    @Environment(\.palette) private var palette
    @State private var isNarrow = false
    @State private var showsSidebar = false

    var body: some View {
        HStack(spacing: 0) {
            if !isNarrow { Sidebar(model: model) {} }
            SectionView(model: model, section: model.section, destination: model.path(of: model.section).last)
                .environment(\.sidebar, isNarrow ? $showsSidebar : nil)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .leading) {
            if isNarrow, showsSidebar {
                ZStack(alignment: .leading) {
                    Color.black.opacity(0.3).onTapGesture { showsSidebar = false }.accessibilityHidden(true)
                    Sidebar(model: model) { showsSidebar = false }.transition(.move(edge: .leading))
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: showsSidebar)
        .onGeometryChange(for: Bool.self) { $0.size.width < 860 } action: {
            isNarrow = $0
            showsSidebar = false
        }
        // The server may be updating by itself since it started.
        .onChange(of: model.server.api?.base, initial: true) { if model.server.api != nil { model.updates.watch() } }
        .overlay(alignment: .bottom) { NoticeView(notices: model.notices).padding(24) }
    }
}

private struct Sidebar: View {
    let model: AppModel
    let chosen: () -> Void
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            // Only the buttons of the window: beside them the brand looks squeezed.
            WindowHandle().frame(height: headerHeight)
            // Over the icons and the names of the sections.
            HStack(spacing: 9) {
                Image(.brand).resizable().frame(width: 26, height: 26)
                Text(verbatim: "traçô").font(.system(size: 19, weight: .black)).tracking(1).foregroundStyle(palette.accentText)
                    // Its letters have no height above but the accent: without this they look lower than the icon.
                    .offset(y: -1.5)
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 15)
            .frame(height: 40)
            .background { WindowHandle() }
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(AppSection.allCases, id: \.self) { section in
                        Button {
                            // Chosen again, it goes back to its start.
                            if model.section == section { model.setPath([], of: section) } else { model.section = section }
                            chosen()
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: section.symbol).font(.icon).frame(width: 20)
                                Text(section.name)
                                Spacer(minLength: 0)
                            }
                        }
                        .buttonStyle(SidebarButton(isOn: model.section == section))
                        .accessibilityAddTraits(model.section == section ? .isSelected : [])
                    }
                }
                .padding(6)
            }
        }
        .frame(width: 232)
        .background(palette.sidebar)
    }
}

private struct SidebarButton: ButtonStyle {
    let isOn: Bool

    func makeBody(configuration: Configuration) -> some View { Look(isOn: isOn, configuration: configuration) }

    private struct Look: View {
        let isOn: Bool
        let configuration: Configuration
        @State private var isOver = false
        @Environment(\.palette) private var palette

        var body: some View {
            configuration.label
                .foregroundStyle(isOn ? palette.accentText : palette.text)
                .padding(.horizontal, 12)
                .frame(height: 54)
                .background(isOn ? palette.accent.opacity(0.22) : palette.text.opacity(configuration.isPressed ? 0.1 : isOver ? 0.06 : 0), in: .rect(cornerRadius: 8))
                .contentShape(.rect)
                .onHover { isOver = $0 }
        }
    }
}

/// A section, or what is open over it.
private struct SectionView: View {
    let model: AppModel
    let section: AppSection
    let destination: Destination?

    var body: some View {
        // Each one starts anew: what it must keep is in the models.
        if let destination { view(destination).id(destination) } else { root }
    }

    @ViewBuilder private var root: some View {
        switch section {
        case .library: LibraryView(model: model, library: model.library)
        case .updates: UpdatesView(model: model, updates: model.updates)
        case .history: HistoryView(model: model, history: model.history)
        case .browse: SourcesView(model: model, sources: model.sources)
        case .downloads: DownloadsView(model: model, downloads: model.downloads)
        case .files: FilesView(model: model)
        case .settings: SettingsView(model: model)
        }
    }

    @ViewBuilder private func view(_ destination: Destination) -> some View {
        switch destination {
        case .manga(let link): DetailsView(model: model, details: model.details(of: link))
        case .source(let source, let search): SourceView(model: model, list: model.list(of: source, search: search))
        case .search(let text): SearchView(model: model, search: model.search(text))
        }
    }
}

/// Where files are opened. Needs no server.
private struct FilesView: View {
    let model: AppModel

    var body: some View {
        Page(model, Text("Files")) {
            StatusPage("Open a comic", icon: "book", "Drop here a CBZ, CBR, CB7, CBT, PDF, image or folder of images.") {
                Button("Open…", action: model.chooseFile).buttonStyle(PillButton(kind: .main))
            }
        }
    }
}

/// Shows what depends on the server once there is one. Being on the screen is what starts it.
struct ServerGate<Content: View>: View {
    private let server: Server
    private let content: () -> Content

    init(_ server: Server, @ViewBuilder content: @escaping () -> Content) {
        self.server = server
        self.content = content
    }

    var body: some View {
        switch server.state {
        case .ready: content()
        case .stopped: LoadingPage().onAppear(perform: server.start)
        case .stopping: LoadingPage()
        case .starting(let status, let fraction):
            StartingView(status: status, fraction: fraction)
        case .failed(let title, let reason):
            FailureView(title: Text(verbatim: title), reason: reason, retry: server.start)
        }
    }
}

/// The first screen of the Linux app.
private struct StartingView: View {
    let status: String
    let fraction: Double?
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 14) {
            Image(.brand).resizable().frame(width: 112, height: 112).accessibilityHidden(true)
            Text(verbatim: "Traçô").font(.system(size: 28, weight: .black)).tracking(2).foregroundStyle(palette.accentText)
            Text(verbatim: status).multilineTextAlignment(.center)
            if let fraction {
                ProgressView(value: fraction).frame(maxWidth: 320)
                Text(fraction, format: .percent.precision(.fractionLength(0))).font(.small.monospacedDigit()).foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct FailureView: View {
    var title = Text("Could not load")
    let reason: String
    let retry: () -> Void

    var body: some View {
        StatusPage(title, icon: "exclamationmark.triangle", Text(verbatim: reason)) {
            Button("Try again", action: retry).buttonStyle(PillButton(kind: .main))
        }
    }
}

/// A list that loads when it appears, and what is said until it has something.
struct LoadedView<Content: View>: View {
    let loader: Loader
    let load: () async -> Void
    @ViewBuilder let content: Content

    var body: some View {
        Group {
            switch loader.loading {
            case .never, .loading: LoadingPage()
            case .failed(let reason): FailureView(reason: reason) { Task { await load() } }
            case .loaded: content
            }
        }
        .task { await load() }
    }
}

extension AppSection {
    var name: LocalizedStringKey {
        switch self {
        case .library: "Library"
        case .updates: "Updates"
        case .history: "History"
        case .browse: "Browse"
        case .downloads: "Downloads"
        case .files: "Files"
        case .settings: "Settings"
        }
    }

    var symbol: String {
        switch self {
        case .library: "square.grid.2x2.fill"
        case .updates: "arrow.triangle.2.circlepath"
        case .history: "clock"
        case .browse: "magnifyingglass"
        case .downloads: "arrow.down.to.line"
        case .files: "folder"
        case .settings: "gearshape.fill"
        }
    }
}
