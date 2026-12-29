import SwiftUI

/// The sources and the extensions that bring them.
struct SourcesView: View {
    let model: AppModel
    @Bindable var sources: SourcesModel
    @State private var showsOptions = false
    @State private var managesStores = false

    var body: some View {
        Page(model: model) {
            HStack(spacing: 4) {
                tab("Sources", "magnifyingglass", .sources)
                tab("Extensions", "puzzlepiece.extension.fill", .extensions)
            }
        } buttons: {
            SearchField(prompt: "Search all sources", text: $sources.search, isAsked: sources.tab == .sources ? $sources.isSearching : .constant(false),
                        submit: model.searchSources)
                .frame(minWidth: 110, idealWidth: 280, maxWidth: 280)
            IconButton("18+ content and languages", "sidebar.right", isOn: showsOptions) { showsOptions.toggle() }
        } content: {
            ServerGate(model.server) {
                SidePanel(isShown: showsOptions) {
                    switch sources.tab {
                    case .sources: LoadedView(loader: sources, load: sources.load) { list }
                    case .extensions: ExtensionsView(model: model, sources: sources, extensions: sources.extensions, managesStores: $managesStores)
                    }
                } options: {
                    SourceOptions(sources: sources)
                }
                // For the results that are in it.
                .task { if case .never = model.library.loading { await model.library.load() } }
            }
        }
        .sheet(isPresented: $managesStores) { ManageStores(extensions: sources.extensions) { await sources.load() } }
    }

    private func tab(_ name: LocalizedStringKey, _ icon: String, _ tab: SourcesModel.Tab) -> some View {
        Button { sources.tab = tab } label: { Label(name, systemImage: icon).font(.strong).padding(.horizontal, 12) }
            .buttonStyle(FlatButton(isOn: sources.tab == tab)).accessibilityAddTraits(sources.tab == tab ? .isSelected : [])
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(sources.groups, id: \.language) { group in
                    BoxGroup(Text(verbatim: group.language)) { ForEach(group.sources, content: row) }
                }
                if sources.groups.allSatisfy({ $0.sources.allSatisfy(\.isLocal) }) {
                    StatusPage("No sources", icon: "puzzlepiece.extension.fill", "Install extensions to get sources to read from.") {
                        Button("View extensions") { sources.tab = .extensions }.buttonStyle(PillButton(kind: .main))
                    }
                }
            }
            .clamped(860)
            .padding(.top, 18)
            .padding(.bottom, 24)
        }
    }

    private func row(_ source: Source) -> some View {
        HStack(spacing: 0) {
            Button { model.open(.source(source, search: "")) } label: {
                HStack(spacing: 12) {
                    IconView(path: source.iconUrl, api: model.server.api, size: 32)
                    RowText(title: Text(verbatim: source.name), details: source.supportsLatest ? Text("Popular and latest") : nil)
                    if source.isNsfw { AdultTag() }
                    Image(systemName: "chevron.right").font(.icon)
                }
                .modifier(RowSpace())
            }
            .buttonStyle(RowButton())
            // Where the files of the local source go. The one of another server is not in this computer.
            if source.isLocal, let folder = model.server.localFolder {
                IconButton("Show in Finder", "folder") { NSWorkspace.shared.open(folder) }.padding(.trailing, 8)
            }
        }
    }
}

struct AdultTag: View {
    @Environment(\.palette) private var palette

    var body: some View {
        Text(verbatim: "18+").font(.system(size: 11, weight: .heavy)).foregroundStyle(palette.red).padding(.horizontal, 6).padding(.vertical, 1)
            .background(palette.red.opacity(0.18), in: .rect(cornerRadius: 6))
    }
}

private struct SourceOptions: View {
    @Bindable var sources: SourcesModel
    /// As they are when it opens: they do not move while being chosen.
    @State private var languages: [String] = []

    var body: some View {
        BoxGroup("Display") { SwitchRow("Show 18+ content", "Sources and extensions marked as 18+", isOn: $sources.showsAdult) }
        BoxGroup("Languages", "Of the sources and extensions shown") {
            ForEach(languages, id: \.self) { language in
                Toggle(isOn: Binding { sources.languages.contains(language) } set: { isOn in
                    if isOn { sources.languages.insert(language) } else { sources.languages.remove(language) }
                }) { RowText(title: Text(verbatim: Language.name(language))) }
                    .toggleStyle(.switch).modifier(RowSpace())
            }
        }
        .onAppear { languages = sources.knownLanguages }
    }
}

private struct ExtensionsView: View {
    let model: AppModel
    let sources: SourcesModel
    @Bindable var extensions: ExtensionsModel
    @Binding var managesStores: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                SearchField(prompt: "Filter extensions", text: $extensions.filter, isAsked: Bindable(sources).isSearching)
                IconButton("Check the repositories for updates", "arrow.clockwise", action: model.refresh).disabled(extensions.isRefreshing)
                Button("Repositories") { managesStores = true }.buttonStyle(PillButton(isSmall: true))
            }
            .padding(EdgeInsets(top: 12, leading: 16, bottom: 6, trailing: 16))
            LoadedView(loader: extensions, load: extensions.load) {
                let groups = extensions.groups { sources.isEnabled($0.lang) && (sources.showsAdult || !$0.isNsfw) }
                if extensions.stores.isEmpty, extensions.extensions.isEmpty {
                    StatusPage("No repositories", icon: "puzzlepiece.extension.fill",
                               "Extensions come from repositories maintained by the community. Add a repository's index URL to get started.") {
                        Button("Add repository") { managesStores = true }.buttonStyle(PillButton(kind: .main))
                    }
                } else if groups.isEmpty {
                    StatusPage("No extensions", icon: "magnifyingglass", "Nothing matches the filter or the chosen languages.")
                } else {
                    List {
                        ForEach(groups, id: \.name) { group in
                            Text(verbatim: "\(group.name) · \(group.extensions.count)").font(.strong).accessibilityAddTraits(.isHeader)
                                .padding(EdgeInsets(top: 18, leading: 10, bottom: 6, trailing: 10)).frame(maxWidth: .infinity, alignment: .leading)
                                .clamped(860).bareRow()
                            ForEach(group.extensions) { row($0).clamped(860).bareRow() }
                        }
                    }
                    .bare()
                }
            }
        }
    }

    private func row(_ item: Extension) -> some View {
        HStack(spacing: 12) {
            IconView(path: item.iconUrl, api: model.server.api, size: 36)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: item.name).font(.strong).lineLimit(1)
                Text(verbatim: "\(Language.name(item.lang)) · v\(item.versionName)" + (item.isObsolete ? " · " + String(localized: "obsolete") : ""))
                    .font(.small).foregroundStyle(.secondary)
            }
            Spacer()
            if item.isNsfw { AdultTag() }
            if extensions.busy.contains(item.id) { ProgressView().controlSize(.small) } else if item.isInstalled {
                if item.hasUpdate { Button("Update") { change(item, .update) }.buttonStyle(PillButton(kind: .main, isSmall: true)) }
                Button("Remove") { change(item, .uninstall) }.buttonStyle(PillButton(kind: .flat, isSmall: true))
            } else {
                Button("Install") { change(item, .install) }.buttonStyle(PillButton(kind: .main, isSmall: true))
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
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

    var body: some View {
        Dialog(title: Text("Repositories"), width: 520) {
            Box {
                HStack(spacing: 8) {
                    TextField("Repository index URL", text: $address).textFieldStyle(.plain).onSubmit(add)
                    if isChanging { ProgressView().controlSize(.small) }
                    IconButton("Add", "plus", isRound: true, action: add).disabled(isChanging || text.isEmpty)
                }
                .modifier(RowSpace())
            }
            Text("Use the index URL published by the repository (it ends in index.min.json or index.pb).")
                .font(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            FailureText(failure: failure)
            if !extensions.stores.isEmpty {
                ScrollView {
                    Box {
                        ForEach(extensions.stores) { store in
                            Row(Text(verbatim: store.name ?? String(localized: "Repository")), Text(verbatim: store.indexUrl)) {
                                IconButton("Remove repository", "trash", isRound: true) { change(store.indexUrl, adding: false) }.disabled(isChanging)
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
            }
        }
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
