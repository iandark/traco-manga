import SwiftUI

/// The window outside the reader: the sidebar and what each section shows.
struct BrowserView: View {
    @Bindable var model: AppModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding { model.section } set: { if let section = $0 { model.section = section } }) {
                ForEach(AppSection.allCases, id: \.self) { Label($0.name, systemImage: $0.symbol) }
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 190, max: 260)
        } detail: {
            switch model.section {
            case .files: FilesView(model: model)
            case .library:
                NavigationStack(path: $model.libraryPath) {
                    ServerGate(model.server) { LibraryView(model: model, library: model.library) }
                        .navigationTitle("Library")
                        .navigationDestination(for: MangaLink.self) { link in
                            ServerGate(model.server) { DetailsView(model: model, details: model.details(of: link)) }
                                .navigationTitle(Text(verbatim: link.title))
                        }
                }
            case .history:
                NavigationStack(path: $model.historyPath) {
                    ServerGate(model.server) { HistoryView(model: model, history: model.history) }
                        .navigationTitle("History")
                        .navigationDestination(for: MangaLink.self) { link in
                            ServerGate(model.server) { DetailsView(model: model, details: model.details(of: link)) }
                                .navigationTitle(Text(verbatim: link.title))
                        }
                }
            }
        }
        .overlay(alignment: .bottom) { NoticeView(notices: model.notices).padding() }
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
            Button("Open…", action: model.chooseFile).buttonStyle(.borderedProminent)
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
            Button("Try again", action: retry).buttonStyle(.borderedProminent)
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
        case .history: "History"
        }
    }

    var symbol: String {
        switch self {
        case .files: "folder"
        case .library: "books.vertical"
        case .history: "clock"
        }
    }
}
