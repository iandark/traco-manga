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
        // Views of their own: what changes while reading must not rebuild the canvas, which loses frames.
        .overlay { PageStatus(reader: reader) }
        .overlay(alignment: .top) { TopBar(reader: reader, close: close) }
        .overlay(alignment: .bottom) { BottomBar(reader: reader) }
        .onContinuousHover { if case .active = $0 { reader.showBar() } }
    }
}

/// Over the page while it loads, or when it failed.
private struct PageStatus: View {
    let reader: Reader
    @Environment(\.palette) private var palette

    var body: some View {
        if let failure = reader.pagesOnScreen.lazy.compactMap({ reader.failures[$0] }).first {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle").font(.system(size: 40)).opacity(0.5)
                Text("Failed to load page").font(.subtitle)
                Text(verbatim: failure).multilineTextAlignment(.center)
            }
            .frame(maxWidth: 420)
            .padding(24)
            .background(palette.popover, in: .rect(cornerRadius: 12))
            .allowsHitTesting(false)
        } else if reader.isLoading {
            ProgressView().controlSize(.large).allowsHitTesting(false)
        }
    }
}

/// What the two bars share: over the page, and gone when nothing moves.
private struct ReaderBar: ViewModifier {
    let reader: Reader
    let edge: VerticalEdge

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 12)
            .foregroundStyle(.white)
            .background {
                let ink = Color(red: 5 / 255, green: 8 / 255, blue: 14 / 255)
                LinearGradient(colors: [ink.opacity(0.92), ink.opacity(0.7)], startPoint: edge == .top ? .top : .bottom, endPoint: edge == .top ? .bottom : .top)
            }
            .onHover {
                reader.pointerOverBar = $0
                if !$0 { reader.showBar() }
            }
            .transition(.opacity)
    }
}

/// What is read, and how.
private struct TopBar: View {
    @Bindable var reader: Reader
    let close: () -> Void

    var body: some View {
        ZStack { if reader.barShown { bar } }.animation(.easeOut(duration: 0.2), value: reader.barShown)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            IconButton("Back", "chevron.left", help: "Back  (Esc)", isRound: true, action: close)
            VStack(alignment: .leading, spacing: 0) {
                Text(verbatim: reader.chapter?.manga.title ?? reader.book.title).font(.strong)
                Group {
                    if reader.chapter == nil { Text("\(reader.book.pageCount) pages") } else { Text(verbatim: reader.book.title) }
                }
                .font(.small).opacity(0.7)
            }
            .lineLimit(1)
            .allowsHitTesting(false)
            Spacer(minLength: 0)
            if reader.mode != .webtoon {
                Button {
                    reader.direction = reader.direction == .leftToRight ? .rightToLeft : .leftToRight
                } label: {
                    Text(reader.isRightToLeft ? "Right → Left" : "Left → Right").font(.strong).padding(.horizontal, 10)
                }
                .buttonStyle(FlatButton())
                .help(reader.isRightToLeft ? "Read from right to left (manga)" : "Read from left to right")
                Picker("Page fit", selection: $reader.fit) { ForEach(PageFit.allCases, id: \.self) { Text($0.name) } }.help("Page fit  (Z)")
            }
            Picker("Reading mode", selection: $reader.mode) { ForEach(ReadingMode.allCases, id: \.self) { Text($0.name) } }.help("Reading mode  (M)")
            IconButton("Full screen", "arrow.up.left.and.arrow.down.right", help: "Full screen  (F)", isRound: true) { reader.canvas?.toggleFullScreen() }
        }
        .pickerStyle(.menu).labelsHidden().fixedSize(horizontal: false, vertical: true)
        .padding(.leading, windowButtonsWidth - 12)
        .frame(height: headerHeight)
        .background { WindowHandle() }
        .modifier(ReaderBar(reader: reader, edge: .top))
    }
}

/// The chapters around, the page slider, and the notices.
private struct BottomBar: View {
    let reader: Reader
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            NoticeView(notices: reader.notices).padding(24)
            if reader.barShown { bar }
        }
        .animation(.easeOut(duration: 0.2), value: reader.barShown)
    }

    private var bar: some View {
        HStack(spacing: 10) {
            if let chapter = reader.chapter {
                IconButton("Previous chapter", "backward.end.fill", help: "Previous chapter  ([)", isRound: true) { reader.previousChapter() }.disabled(!chapter.has(-1))
            }
            Text(verbatim: pageNumbers).monospacedDigit().frame(minWidth: 72).accessibilityHidden(true)
            if reader.book.pageCount > 1 {
                Slider(value: Binding { Double(reader.current) } set: { reader.go(to: Int($0.rounded())) },
                       in: 0...Double(reader.book.pageCount - 1)) { Text("Page") }
                    .labelsHidden()
                    .accessibilityValue(reader.pageDescription)
                    // The start is on the side where reading starts.
                    .environment(\.layoutDirection, reader.isRightToLeft ? .rightToLeft : .leftToRight)
            } else { Spacer() }
            if let chapter = reader.chapter {
                IconButton("Next chapter", "forward.end.fill", help: "Next chapter  (])", isRound: true, action: reader.nextChapter).disabled(!chapter.has(1))
            }
        }
        .frame(height: 46)
        .modifier(ReaderBar(reader: reader, edge: .bottom))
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
