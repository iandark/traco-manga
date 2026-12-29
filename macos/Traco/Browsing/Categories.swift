import SwiftUI

/// Creates, renames, orders and deletes the categories. Each change is made at once.
struct ManageCategories: View {
    let api: API
    let changed: () async -> Void
    @State private var categories: [Category]?
    @State private var newName = ""
    @State private var failure: String?

    var body: some View {
        Dialog(title: Text("Categories"), width: 420) {
            Box {
                HStack(spacing: 8) {
                    TextField("New category", text: $newName).textFieldStyle(.plain).onSubmit(create)
                    IconButton("Add", "plus", isRound: true, action: create).disabled(name(newName).isEmpty)
                }
                .modifier(RowSpace())
            }
            if let categories {
                if categories.isEmpty { Text("No categories yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity) } else {
                    ScrollView {
                        Box { ForEach(Array(categories.enumerated()), id: \.element.id) { index, category in row(category, index, categories.count) } }
                    }
                    .frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
            }
            Text("Manga without a category appear under “Uncategorized”. Deleting a category does not remove its manga from the library.")
                .font(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            FailureText(failure: failure)
        }
        .task { await load() }
    }

    private func row(_ category: Category, _ index: Int, _ count: Int) -> some View {
        HStack(spacing: 2) {
            CategoryName(name: category.name) { new in change { try await api.renameCategory(category.id, new) } }
            IconButton("Move up", "chevron.up", isRound: true) { move(category, to: index) }.disabled(index == 0)
            IconButton("Move down", "chevron.down", isRound: true) { move(category, to: index + 2) }.disabled(index == count - 1)
            IconButton("Delete category", "trash", isRound: true) { change { try await api.deleteCategory(category.id) } }
        }
        .modifier(RowSpace())
    }

    private func name(_ text: String) -> String { text.trimmingCharacters(in: .whitespaces) }

    private func create() {
        let new = name(newName)
        if new.isEmpty { return }
        newName = ""
        change { try await api.createCategory(new) }
    }

    /// `position` from 1, as the server counts.
    private func move(_ category: Category, to position: Int) { change { try await api.moveCategory(category.id, to: position) } }

    private func change(_ request: @escaping () async throws -> Void) {
        Task {
            failure = nil
            do { try await request() } catch { failure = error.localizedDescription }
            await load()
            await changed()
        }
    }

    private func load() async {
        do { categories = try await api.categories() } catch { failure = error.localizedDescription }
    }
}

/// Saved with Return, or on leaving the field.
private struct CategoryName: View {
    let name: String
    let rename: (String) -> Void
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("Name", text: $text).labelsHidden().textFieldStyle(.plain).focused($isFocused)
            .onChange(of: name, initial: true) { text = name }
            .onSubmit(save)
            .onChange(of: isFocused) { if !isFocused { save() } }
    }

    private func save() {
        let new = text.trimmingCharacters(in: .whitespaces)
        if new.isEmpty { text = name } else if new != name { rename(new) }
    }
}

/// The categories of one manga.
struct ChooseCategories: View {
    let api: API
    let manga: Int
    let changed: () async -> Void
    @State private var categories: [Category]?
    @State private var before: Set<Int> = []
    @State private var chosen: Set<Int> = []
    @State private var failure: String?
    @State private var manages = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Dialog(title: Text("Manga categories"), width: 380) {
            if let categories {
                if categories.isEmpty { Text("No categories yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity) } else {
                    ScrollView {
                        Box {
                            ForEach(categories) { category in
                                Toggle(isOn: Binding { chosen.contains(category.id) } set: { isOn in
                                    if isOn { chosen.insert(category.id) } else { chosen.remove(category.id) }
                                }) { RowText(title: Text(verbatim: category.name)).padding(.leading, 6).contentShape(.rect) }
                                    .toggleStyle(.checkbox).modifier(RowSpace())
                            }
                        }
                    }
                    .frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 60)
            }
            FailureText(failure: failure)
            VStack(spacing: 8) {
                Button("Manage categories…") { manages = true }.buttonStyle(PillButton(kind: .flat, isSmall: true, fills: true))
                Button("Save", action: save).buttonStyle(PillButton(kind: .main, fills: true)).keyboardShortcut(.defaultAction).disabled(categories == nil)
            }
        }
        .task { await load() }
        .sheet(isPresented: $manages) {
            ManageCategories(api: api) {
                await load()
                await changed()
            }
        }
    }

    private func load() async {
        do {
            let list = try await api.categories(), current = try await api.categories(ofManga: manga)
            // What was chosen and not saved yet stays.
            let added = chosen.subtracting(before), removed = before.subtracting(chosen)
            chosen = current.union(added).subtracting(removed).intersection(list.map(\.id))
            (categories, before) = (list, current)
        } catch { failure = error.localizedDescription }
    }

    private func save() {
        let adding = chosen.subtracting(before), removing = before.subtracting(chosen)
        if adding.isEmpty, removing.isEmpty { return dismiss() }
        Task {
            do {
                try await api.setCategories(ofManga: manga, adding: adding, removing: removing)
                await changed()
                dismiss()
            } catch { failure = error.localizedDescription }
        }
    }
}

struct FailureText: View {
    let failure: String?
    @Environment(\.palette) private var palette

    var body: some View {
        if let failure { Text(verbatim: failure).foregroundStyle(palette.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
    }
}
