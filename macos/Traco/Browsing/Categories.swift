import SwiftUI

/// Creates, renames, orders and deletes the categories. Each change is made at once.
struct ManageCategories: View {
    let api: API
    let changed: () async -> Void
    @State private var categories: [Category]?
    @State private var newName = ""
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Categories").font(.headline)
            HStack {
                TextField("New category", text: $newName).onSubmit(create)
                Button("Add", action: create).disabled(name(newName).isEmpty)
            }
            if let categories {
                List {
                    ForEach(Array(categories.enumerated()), id: \.element.id) { index, category in row(category, index, categories.count) }
                        .onMove { from, to in
                            guard let from = from.first else { return }
                            move(categories[from], to: to > from ? to : to + 1)
                        }
                }
                .frame(height: 240)
                .overlay { if categories.isEmpty { Text("No categories yet.").foregroundStyle(.secondary) } }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            }
            Text("Manga without a category appear under “Uncategorized”. Deleting a category does not remove its manga from the library.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            FailureText(failure: failure)
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding()
        .frame(width: 420)
        .task { await load() }
    }

    private func row(_ category: Category, _ index: Int, _ count: Int) -> some View {
        HStack {
            CategoryName(name: category.name) { new in change { try await api.renameCategory(category.id, new) } }
            Button("Move up", systemImage: "chevron.up") { move(category, to: index) }.disabled(index == 0)
            Button("Move down", systemImage: "chevron.down") { move(category, to: index + 2) }.disabled(index == count - 1)
            Button("Delete category", systemImage: "trash") { change { try await api.deleteCategory(category.id) } }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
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
        TextField("Name", text: $text).labelsHidden().focused($isFocused)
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
        VStack(alignment: .leading, spacing: 12) {
            Text("Manga categories").font(.headline)
            if let categories {
                List(categories) { category in
                    Toggle(isOn: Binding { chosen.contains(category.id) } set: { isOn in
                        if isOn { chosen.insert(category.id) } else { chosen.remove(category.id) }
                    }) { Text(verbatim: category.name) }
                }
                .frame(height: 220)
                .overlay { if categories.isEmpty { Text("No categories yet.").foregroundStyle(.secondary) } }
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 220)
            }
            FailureText(failure: failure)
            HStack {
                Button("Manage categories…") { manages = true }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(categories == nil)
            }
        }
        .padding()
        .frame(width: 420)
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

    var body: some View {
        if let failure { Text(verbatim: failure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
    }
}
