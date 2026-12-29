import SwiftUI

/// The window outside the reader: the sidebar and what each section shows.
struct BrowserView: View {
    let model: AppModel
    @Environment(\.palette) private var palette

    var body: some View {
        NavigationSplitView {
            List(selection: Binding { model.section } set: { if let section = $0 { model.section = section } }) {
                ForEach(AppSection.allCases, id: \.self) { Label($0.name, systemImage: $0.symbol) }
            }
            .themed(palette, isSidebar: true)
            .navigationSplitViewColumnWidth(min: 150, ideal: 190, max: 260)
        } detail: {
            if model.section == .files { FilesView(model: model).themed(palette) } else {
                SectionView(model: model, section: model.section).id(model.section)
            }
        }
        // The server may be updating by itself since it started.
        .onChange(of: model.server.api?.base, initial: true) { if model.server.api != nil { model.updates.watch() } }
        .overlay(alignment: .bottom) { NoticeView(notices: model.notices).padding() }
    }
}

/// A section of the server, and what is open over it.
private struct SectionView: View {
    let model: AppModel
    let section: AppSection
    @Environment(\.palette) private var palette

    var body: some View {
        NavigationStack(path: Binding { model.path(of: section) } set: { model.setPath($0, of: section) }) {
            ServerGate(model.server) { root }
                .themed(palette)
                .navigationTitle(section.name)
                .navigationDestination(for: Destination.self) { destination in
                    ServerGate(model.server) { view(destination) }.themed(palette)
                }
        }
    }

    @ViewBuilder private var root: some View {
        switch section {
        case .files: EmptyView()
        case .library: LibraryView(model: model, library: model.library)
        case .updates: UpdatesView(model: model, updates: model.updates)
        case .history: HistoryView(model: model, history: model.history)
        case .browse: SourcesView(model: model, sources: model.sources)
        case .downloads: DownloadsView(model: model, downloads: model.downloads)
        }
    }

    @ViewBuilder private func view(_ destination: Destination) -> some View {
        switch destination {
        case .manga(let link): DetailsView(model: model, details: model.details(of: link)).navigationTitle(Text(verbatim: link.title))
        case .source(let source, let search):
            SourceView(model: model, list: model.list(of: source, search: search)).navigationTitle(Text(verbatim: source.name))
        case .search(let text): SearchView(model: model, search: model.search(text)).navigationTitle(Text("Search: \(text)"))
        }
    }
}

/// Where files are opened. Needs no server.
private struct FilesView: View {
    let model: AppModel

    var body: some View {
        ContentUnavailableView {
            Label("Open a comic", systemImage: "book")
        } description: {
            Text("Drop here a CBZ, CBR, CB7, CBT, PDF, image or folder of images.")
        } actions: {
            Button("Open…", action: model.chooseFile).prominent()
        }
        .navigationTitle(Text(verbatim: "Traçô"))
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
        case .stopped: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity).onAppear(perform: server.start)
        case .stopping: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .starting(let status, let fraction):
            Group {
                if let fraction {
                    ProgressView(value: fraction) { Text(verbatim: status) } currentValueLabel: { Text(fraction, format: .percent.precision(.fractionLength(0))) }
                        .frame(maxWidth: 320)
                } else {
                    ProgressView { Text(verbatim: status) }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .failed(let title, let reason):
            FailureView(title: Text(verbatim: title), reason: reason, retry: server.start)
        }
    }
}

struct FailureView: View {
    var title = Text("Could not load")
    let reason: String
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label { title } icon: { Image(systemName: "exclamationmark.triangle") }
        } description: {
            Text(verbatim: reason).textSelection(.enabled)
        } actions: {
            Button("Try again", action: retry).prominent()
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
            case .never, .loading: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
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
        case .files: "Files"
        case .library: "Library"
        case .updates: "Updates"
        case .history: "History"
        case .browse: "Browse"
        case .downloads: "Downloads"
        }
    }

    var symbol: String {
        switch self {
        case .files: "folder"
        case .library: "books.vertical"
        case .updates: "bell"
        case .history: "clock"
        case .browse: "globe"
        case .downloads: "arrow.down.circle"
        }
    }
}
