import SwiftUI

/// The sources and the extensions that bring them.
struct SourcesView: View {
    let model: AppModel
    @Bindable var sources: SourcesModel
    @State private var showsOptions = false
    @State private var managesStores = false

    var body: some View {
        Group {
            switch sources.tab {
            case .sources:
                LoadedView(loader: sources, load: sources.load) { list }
                    .searchable(text: $sources.search, isPresented: $sources.isSearching, prompt: "Search all sources")
                    .onSubmit(of: .search, model.searchSources)
            case .extensions:
                ExtensionsView(model: model, sources: sources, extensions: sources.extensions, managesStores: $managesStores)
            }
        }
        .toolbar {
            Picker("Section", selection: $sources.tab) {
                Text("Sources").tag(SourcesModel.Tab.sources)
                Text("Extensions").tag(SourcesModel.Tab.extensions)
            }
            .pickerStyle(.segmented)
            if sources.tab == .extensions {
                Button("Check the repositories for updates", systemImage: "arrow.clockwise", action: model.refresh)
                    .help("Check the repositories for updates").disabled(sources.extensions.isRefreshing)
                Button("Repositories", systemImage: "shippingbox") { managesStores = true }.help("Repositories")
            }
            Button("18+ content and languages", systemImage: "line.3.horizontal.decrease.circle") { showsOptions.toggle() }
                .help("18+ content and languages")
                .popover(isPresented: $showsOptions, arrowEdge: .bottom) { SourceOptions(sources: sources) }
        }
        .sheet(isPresented: $managesStores) { ManageStores(extensions: sources.extensions) { await sources.load() } }
        // For the results that are in it.
        .task { if case .never = model.library.loading { await model.library.load() } }
    }

    private var list: some View {
        List {
            ForEach(sources.groups, id: \.language) { group in
                Section { ForEach(group.sources, content: row) } header: { Text(verbatim: group.language) }
            }
            if sources.groups.allSatisfy({ $0.sources.allSatisfy(\.isLocal) }) {
                ContentUnavailableView {
                    Label("No sources", systemImage: "puzzlepiece.extension")
                } description: {
                    Text("Install extensions to get sources to read from.")
                } actions: {
                    Button("View extensions") { sources.tab = .extensions }.prominent()
                }
                .listRowSeparator(.hidden)
            }
        }
    }

    private func row(_ source: Source) -> some View {
        HStack {
            Button { model.open(.source(source, search: "")) } label: {
                HStack {
                    IconView(path: source.iconUrl, api: model.server.api, size: 32)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: source.name)
                        if source.supportsLatest { Text("Popular and latest").font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if source.isNsfw { AdultTag() }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            // Where the files of the local source go. The one of another server is not in this computer.
            if source.isLocal, let folder = model.server.localFolder {
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.open(folder) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
            }
        }
        .padding(.vertical, 2)
    }
}

struct AdultTag: View {
    var body: some View {
        Text(verbatim: "18+").font(.caption.bold()).foregroundStyle(.red).padding(.horizontal, 6).padding(.vertical, 1)
            .overlay { Capsule().stroke(.red.opacity(0.6)) }
    }
}

private struct SourceOptions: View {
    @Bindable var sources: SourcesModel
    /// As they are when it opens: they do not move while being chosen.
    @State private var languages: [String] = []

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $sources.showsAdult) {
                    Text("Show 18+ content")
                    Text("Sources and extensions marked as 18+")
                }
            }
            Section {
                ForEach(languages, id: \.self) { language in
                    Toggle(isOn: Binding { sources.languages.contains(language) } set: { isOn in
                        if isOn { sources.languages.insert(language) } else { sources.languages.remove(language) }
                    }) { Text(verbatim: Language.name(language)) }
                }
            } header: {
                Text("Languages")
                Text("Of the sources and extensions shown")
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .formStyle(.grouped)
        .frame(width: 320, height: 420)
        .onAppear { languages = sources.knownLanguages }
    }
}

private struct ExtensionsView: View {
    let model: AppModel
    let sources: SourcesModel
    @Bindable var extensions: ExtensionsModel
    @Binding var managesStores: Bool

    var body: some View {
        LoadedView(loader: extensions, load: extensions.load) {
            let groups = extensions.groups { sources.isEnabled($0.lang) && (sources.showsAdult || !$0.isNsfw) }
            if extensions.stores.isEmpty, extensions.extensions.isEmpty {
                ContentUnavailableView {
                    Label("No repositories", systemImage: "shippingbox")
                } description: {
                    Text("Extensions come from repositories maintained by the community. Add a repository's index URL to get started.")
                } actions: {
                    Button("Add repository") { managesStores = true }.prominent()
                }
            } else if groups.isEmpty {
                ContentUnavailableView("No extensions", systemImage: "magnifyingglass",
                                       description: Text("Nothing matches the filter or the chosen languages."))
            } else {
                List {
                    ForEach(groups, id: \.name) { group in
                        Section { ForEach(group.extensions, content: row) } header: { Text(verbatim: "\(group.name) · \(group.extensions.count)") }
                    }
                }
            }
        }
        .searchable(text: $extensions.filter, isPresented: Bindable(sources).isSearching, prompt: "Filter extensions")
    }

    private func row(_ item: Extension) -> some View {
        HStack {
            IconView(path: item.iconUrl, api: model.server.api, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name)
                Text(verbatim: "\(Language.name(item.lang)) · v\(item.versionName)" + (item.isObsolete ? " · " + String(localized: "obsolete") : ""))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if item.isNsfw { AdultTag() }
            if extensions.busy.contains(item.id) { ProgressView().controlSize(.small) } else if item.isInstalled {
                if item.hasUpdate { Button("Update") { change(item, .update) } }
                Button("Remove") { change(item, .uninstall) }
            } else {
                Button("Install") { change(item, .install) }
            }
        }
        .padding(.vertical, 2)
    }

    private func change(_ item: Extension, _ action: ExtensionAction) {
        Task { if await extensions.change(item, action) { await sources.load() } }
    }
}

/// The repositories that the extensions come from.
private struct ManageStores: View {
    let extensions: ExtensionsModel
    let changed: () async -> Void
    @State private var address = ""
    @State private var failure: String?
    @State private var isChanging = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Repositories").font(.headline)
            HStack {
                TextField("Repository index URL", text: $address).onSubmit(add)
                if isChanging { ProgressView().controlSize(.small) }
                Button("Add", action: add).disabled(isChanging || text.isEmpty)
            }
            Text("Use the index URL published by the repository (it ends in index.min.json or index.pb).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            List(extensions.stores) { store in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: store.name ?? String(localized: "Repository"))
                        Text(verbatim: store.indexUrl).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button("Remove repository", systemImage: "trash") { change(store.indexUrl, adding: false) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Remove repository").disabled(isChanging)
                }
            }
            .frame(height: 180)
            FailureText(failure: failure)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding()
        .frame(width: 520)
    }

    private var text: String { address.trimmingCharacters(in: .whitespaces) }

    private func add() { if !text.isEmpty, !isChanging { change(text, adding: true) } }

    private func change(_ index: String, adding: Bool) {
        (isChanging, failure) = (true, nil)
        Task {
            do {
                try await extensions.changeStore(index, adding: adding)
                if adding { address = "" }
                await changed()
            } catch { failure = error.localizedDescription }
            isChanging = false
        }
    }
}
