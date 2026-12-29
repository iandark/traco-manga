import SwiftUI

struct ReaderView: View {
    @Bindable var reader: Reader
    let close: () -> Void

    var body: some View {
        ZStack {
            // Another canvas for each mode; the reader keeps the page.
            if reader.mode == .webtoon { Canvas(reader: reader, make: WebtoonCanvas.init) } else { Canvas(reader: reader, make: PagedCanvas.init) }
        }
        .contextMenu { ReaderMenu(reader: reader) }
        // Views of their own: what changes while reading must not rebuild the toolbar, which loses frames.
        .overlay { PageStatus(reader: reader) }
        .overlay(alignment: .bottom) { BottomBar(reader: reader) }
        .onContinuousHover { if case .active = $0 { reader.showBar() } }
        .navigationTitle(Text(verbatim: reader.chapter.map { "\($0.manga.title) – \(reader.book.title)" } ?? reader.book.title))
        .navigationSubtitle("\(reader.book.pageCount) pages")
        .windowToolbarFullScreenVisibility(.onHover)
        .toolbar { toolbar }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            Button("Back", systemImage: "chevron.backward", action: close).help("Back  (Esc)")
        }
        if let chapter = reader.chapter, chapter.chapters.count > 1 {
            ToolbarItemGroup(placement: .navigation) {
                Button("Previous chapter", systemImage: "backward.end") { reader.previousChapter() }
                    .help("Previous chapter  ([)").disabled(!chapter.has(-1))
                Button("Next chapter", systemImage: "forward.end", action: reader.nextChapter)
                    .help("Next chapter  (])").disabled(!chapter.has(1))
            }
        }
        ToolbarItemGroup(placement: .primaryAction) {
            if reader.mode != .webtoon {
                Button {
                    reader.direction = reader.direction == .leftToRight ? .rightToLeft : .leftToRight
                } label: {
                    Text(reader.isRightToLeft ? "Right → Left" : "Left → Right")
                }
                .help(reader.isRightToLeft ? "Read from right to left (manga)" : "Read from left to right")
                Picker("Page fit", selection: $reader.fit) { ForEach(PageFit.allCases, id: \.self) { Text($0.name) } }
                    .help("Page fit  (Z)")
            }
            Picker("Reading mode", selection: $reader.mode) { ForEach(ReadingMode.allCases, id: \.self) { Text($0.name) } }
                .help("Reading mode  (M)")
        }
    }
}

/// Over the page while it loads, or when it failed.
private struct PageStatus: View {
    let reader: Reader

    var body: some View {
        if let failure = reader.pagesOnScreen.lazy.compactMap({ reader.failures[$0] }).first {
            ContentUnavailableView("Failed to load page", systemImage: "exclamationmark.triangle", description: Text(verbatim: failure))
                .fixedSize()
                .padding()
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
                .allowsHitTesting(false)
        } else if reader.isLoading {
            ProgressView().controlSize(.large).allowsHitTesting(false)
        }
    }
}

/// The page slider, which hides by itself, and the notices.
private struct BottomBar: View {
    let reader: Reader

    var body: some View {
        VStack {
            NoticeView(notices: reader.notices)
            if reader.barShown { bar.transition(.opacity) }
        }
        .padding()
        .animation(.easeOut(duration: 0.2), value: reader.barShown)
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Text(verbatim: pageNumbers).monospacedDigit().accessibilityHidden(true)
            if reader.book.pageCount > 1 {
                Slider(value: Binding { Double(reader.current) } set: { reader.go(to: Int($0.rounded())) },
                       in: 0...Double(reader.book.pageCount - 1)) { Text("Page") }
                    .labelsHidden()
                    .accessibilityValue(reader.pageDescription)
                    // The start is on the side where reading starts.
                    .environment(\.layoutDirection, reader.isRightToLeft ? .rightToLeft : .leftToRight)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: 640)
        .background(.regularMaterial, in: .capsule)
        .onHover {
            reader.pointerOverBar = $0
            if !$0 { reader.showBar() }
        }
    }

    private var pageNumbers: String {
        let pages = reader.pagesOnScreen.map { String($0 + 1) }.joined(separator: "–")
        return "\(pages) / \(reader.book.pageCount)"
    }
}

/// The preferences of the reader, in the View menu and in the context menu.
struct ReaderMenu: View {
    @Bindable var reader: Reader

    var body: some View {
        Picker("Reading mode", selection: $reader.mode) {
            ForEach(Array(ReadingMode.allCases.enumerated()), id: \.element) { index, mode in
                Text(mode.name).keyboardShortcut(KeyEquivalent(Character(String(index + 1))))
            }
        }
        .pickerStyle(.inline)
        if reader.mode == .webtoon {
            Button("Zoom In", action: reader.zoomIn).keyboardShortcut("+")
            Button("Zoom Out", action: reader.zoomOut).keyboardShortcut("-")
        } else {
            Picker("Page fit", selection: $reader.fit) { ForEach(PageFit.allCases, id: \.self) { Text($0.name) } }
            Toggle("Read from right to left (manga)", isOn: Binding { reader.direction == .rightToLeft } set: {
                reader.direction = $0 ? .rightToLeft : .leftToRight
            })
        }
    }
}

private struct Canvas<View: PageScrollView>: NSViewRepresentable {
    let reader: Reader
    let make: (Reader) -> View

    func makeNSView(context: Context) -> View { make(reader) }
    // The reader tells the canvas what changes.
    func updateNSView(_ view: View, context: Context) {}
}

extension ReadingMode {
    var name: LocalizedStringKey {
        switch self {
        case .single: "Single page"
        case .double: "Double page"
        case .webtoon: "Webtoon"
        }
    }
}

extension PageFit {
    var name: LocalizedStringKey {
        switch self {
        case .page: "Fit page"
        case .width: "Fit width"
        case .height: "Fit height"
        case .original: "Original size"
        }
    }
}
