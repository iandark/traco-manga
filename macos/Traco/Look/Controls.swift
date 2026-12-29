import SwiftUI

/// The buttons, fields and rows of the Linux app (libadwaita), drawn in SwiftUI with the colors of the theme.

// MARK: Buttons

/// An icon, or a short text, with nothing behind until the pointer is over it.
struct FlatButton: ButtonStyle {
    var isOn = false
    var isRound = false

    func makeBody(configuration: Configuration) -> some View { Look(style: self, configuration: configuration) }

    private struct Look: View {
        let style: FlatButton
        let configuration: Configuration
        @State private var isOver = false
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.icon)
                .frame(minWidth: 34, minHeight: 34)
                .background(palette.text.opacity(opacity), in: .rect(cornerRadius: style.isRound ? 17 : 9))
                .contentShape(.rect)
                .opacity(isEnabled ? 1 : 0.4)
                .onHover { isOver = $0 }
        }

        private var opacity: Double {
            if !isEnabled { return 0 }
            return (configuration.isPressed ? 0.16 : isOver ? 0.08 : 0) + (style.isOn ? 0.1 : 0)
        }
    }
}

/// A button with round ends.
struct PillButton: ButtonStyle {
    enum Kind { case main, plain, chosen, flat }

    var kind = Kind.plain
    var isSmall = false
    /// As wide as there is.
    var fills = false

    func makeBody(configuration: Configuration) -> some View { Look(style: self, configuration: configuration) }

    private struct Look: View {
        let style: PillButton
        let configuration: Configuration
        @State private var isOver = false
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.strong)
                .lineLimit(1)
                .foregroundStyle(style.kind == .main ? palette.onAccent : style.kind == .chosen ? palette.accentText : palette.text)
                .padding(.horizontal, style.isSmall ? 14 : 32)
                .frame(maxWidth: style.fills ? .infinity : nil, minHeight: style.isSmall ? 26 : 44)
                .background {
                    Capsule().fill(background)
                    if isEnabled { Capsule().fill(palette.text.opacity(configuration.isPressed ? 0.14 : isOver ? 0.06 : 0)) }
                }
                .contentShape(.capsule)
                .opacity(isEnabled ? 1 : 0.5)
                .onHover { isOver = $0 }
        }

        private var background: Color {
            switch style.kind {
            case .main: palette.accent
            case .plain: palette.fill
            case .chosen: palette.accent.opacity(0.25)
            case .flat: .clear
            }
        }
    }
}

/// The filters over a list, of which one is chosen.
struct TabButton: View {
    let name: Text
    var count: Int?
    let isOn: Bool
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(spacing: 9) {
                name
                if let count { Text(count, format: .number.grouping(.never)).font(.small.bold().monospacedDigit()).opacity(0.7) }
            }
        }
        .buttonStyle(PillButton(kind: isOn ? .main : .flat, isSmall: true))
        .accessibilityLabel(count.map { name + Text(verbatim: "  \($0)") } ?? name)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// A button that is only an icon. What it does is said to VoiceOver, and by the pointer over it.
struct IconButton: View {
    let name: LocalizedStringKey
    let icon: String
    var help: LocalizedStringKey?
    var isOn = false
    var isRound = false
    let action: () -> Void

    init(_ name: LocalizedStringKey, _ icon: String, help: LocalizedStringKey? = nil, isOn: Bool = false, isRound: Bool = false, action: @escaping () -> Void) {
        (self.name, self.icon, self.help, self.isOn, self.isRound, self.action) = (name, icon, help, isOn, isRound, action)
    }

    var body: some View {
        Button(name, systemImage: icon, action: action).labelStyle(.iconOnly).buttonStyle(FlatButton(isOn: isOn, isRound: isRound)).help(help ?? name)
    }
}

// MARK: Fields

struct SearchField: View {
    let prompt: LocalizedStringKey
    @Binding var text: String
    /// Asked by the menu.
    var isAsked: Binding<Bool> = .constant(false)
    var submit: () -> Void = {}
    @FocusState private var isFocused: Bool
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.icon).opacity(0.7).accessibilityHidden(true)
            TextField(prompt, text: $text, prompt: Text(prompt).foregroundStyle(palette.text.opacity(0.5))).textFieldStyle(.plain).focused($isFocused)
                .onSubmit(submit)
                .onExitCommand {
                    text = ""
                    isFocused = false
                }
            if !text.isEmpty {
                Button("Clear search", systemImage: "xmark.circle.fill") { text = "" }.labelStyle(.iconOnly).buttonStyle(.plain).opacity(0.7)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 34)
        .background(palette.fill, in: .rect(cornerRadius: 9))
        .overlay { if isFocused { RoundedRectangle(cornerRadius: 9).strokeBorder(palette.accent.opacity(0.7), lineWidth: 2) } }
        .contentShape(.rect)
        .onTapGesture { isFocused = true }
        .onChange(of: isAsked.wrappedValue, initial: true) {
            guard isAsked.wrappedValue else { return }
            isFocused = true
            isAsked.wrappedValue = false
        }
    }
}

/// A field that is a row of a box.
struct FieldRow: View {
    let name: LocalizedStringKey
    @Binding var text: String
    var prompt: String?
    var isSecret = false

    var body: some View {
        HStack(spacing: 12) {
            Text(name).accessibilityHidden(true)
            Group {
                if isSecret { SecureField(name, text: $text) } else { TextField(name, text: $text, prompt: prompt.map { Text(verbatim: $0) }) }
            }
            .labelsHidden().textFieldStyle(.plain).multilineTextAlignment(.trailing)
        }
        .modifier(RowSpace())
    }
}

// MARK: Boxes of rows

/// Rows one over the other in a box with round corners, with a line between them.
struct Box<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.palette) private var palette

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row
                    if row.id != rows.last?.id { Rectangle().fill(palette.line).frame(height: 1) }
                }
            }
        }
        .background(palette.card)
        .clipShape(.rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(palette.text.opacity(0.06)) }
    }
}

/// A box with what it is about over it.
struct BoxGroup<Content: View>: View {
    var title: Text?
    var details: Text?
    @ViewBuilder let content: Content

    init(_ title: LocalizedStringKey, _ details: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.init(Text(title), details.map { Text($0) }, content: content)
    }

    init(_ title: Text?, _ details: Text? = nil, @ViewBuilder content: () -> Content) {
        (self.title, self.details, self.content) = (title, details, content())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                title?.font(.strong).accessibilityAddTraits(.isHeader)
                details?.font(.small).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Box { content }
        }
    }
}

struct RowSpace: ViewModifier {
    func body(content: Content) -> some View { content.padding(.horizontal, 14).padding(.vertical, 9).frame(maxWidth: .infinity, minHeight: 52, alignment: .leading) }
}

struct RowText: View {
    let title: Text
    var details: Text?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            title
            details?.font(.small).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// What a row says, and what is at its end.
struct Row<Trailing: View>: View {
    let title: Text
    var details: Text?
    @ViewBuilder let trailing: Trailing

    init(_ title: LocalizedStringKey, _ details: LocalizedStringKey? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.init(Text(title), details.map { Text($0) }, trailing: trailing)
    }

    init(_ title: Text, _ details: Text? = nil, @ViewBuilder trailing: () -> Trailing) {
        (self.title, self.details, self.trailing) = (title, details, trailing())
    }

    var body: some View {
        HStack(spacing: 12) {
            RowText(title: title, details: details)
            trailing
        }
        .modifier(RowSpace())
    }
}

/// A row that is a button.
struct ActionRow: View {
    let title: Text
    var details: Text?
    let icon: String
    let action: () -> Void

    init(_ title: LocalizedStringKey, _ details: LocalizedStringKey? = nil, icon: String, action: @escaping () -> Void) {
        (self.title, self.details, self.icon, self.action) = (Text(title), details.map { Text($0) }, icon, action)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                RowText(title: title, details: details)
                Image(systemName: icon).font(.icon)
            }
            .modifier(RowSpace())
        }
        .buttonStyle(RowButton())
        .accessibilityLabel(title)
    }
}

/// What is under the pointer is lighter.
struct RowButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Look(configuration: configuration) }

    private struct Look: View {
        let configuration: Configuration
        @State private var isOver = false
        @Environment(\.palette) private var palette
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label.contentShape(.rect).background(palette.text.opacity(!isEnabled ? 0 : configuration.isPressed ? 0.08 : isOver ? 0.04 : 0))
                .opacity(isEnabled ? 1 : 0.5)
                .onHover { isOver = $0 }
        }
    }
}

struct SwitchRow: View {
    let title: LocalizedStringKey
    var details: LocalizedStringKey?
    @Binding var isOn: Bool

    init(_ title: LocalizedStringKey, _ details: LocalizedStringKey? = nil, isOn: Binding<Bool>) {
        (self.title, self.details, _isOn) = (title, details, isOn)
    }

    var body: some View {
        Toggle(isOn: $isOn) { RowText(title: Text(title), details: details.map { Text($0) }) }
            .toggleStyle(.switch)
            // With two texts, the switch itself is left without a name.
            .accessibilityLabel(Text(title))
            .modifier(RowSpace())
    }
}

struct PickerRow<Value: Hashable, Choices: View>: View {
    @Environment(\.palette) private var palette
    let title: LocalizedStringKey
    var details: LocalizedStringKey?
    @Binding var value: Value
    @ViewBuilder let choices: Choices

    init(_ title: LocalizedStringKey, _ details: LocalizedStringKey? = nil, value: Binding<Value>, @ViewBuilder choices: () -> Choices) {
        (self.title, self.details, _value, self.choices) = (title, details, value, choices())
    }

    var body: some View {
        HStack(spacing: 12) {
            RowText(title: Text(title), details: details.map { Text($0) }).accessibilityHidden(true)
            Picker(title, selection: $value) { choices }.labelsHidden().pickerStyle(.menu).buttonStyle(.borderless).fixedSize().tint(palette.text)
        }
        .modifier(RowSpace())
    }
}

// MARK: Long lists

extension View {
    /// A row of a long list, which reuses its views, that looks as if in a box with the ones near it.
    func boxed(isFirst: Bool, isLast: Bool) -> some View { modifier(BoxedRow(isFirst: isFirst, isLast: isLast)) }

    /// A list with nothing of its own around its rows.
    func bare() -> some View { listStyle(.plain).scrollContentBackground(.hidden).environment(\.defaultMinListRowHeight, 1) }
    func bareRow() -> some View { listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear) }

    /// Not wider than this, at the middle.
    func clamped(_ width: CGFloat) -> some View { frame(maxWidth: width).padding(.horizontal, 16).frame(maxWidth: .infinity) }
}

private struct BoxedRow: ViewModifier {
    let isFirst, isLast: Bool
    @Environment(\.palette) private var palette

    func body(content: Content) -> some View {
        let corners = RectangleCornerRadii(topLeading: isFirst ? 12 : 0, bottomLeading: isLast ? 12 : 0, bottomTrailing: isLast ? 12 : 0, topTrailing: isFirst ? 12 : 0)
        content.background(palette.card)
            .overlay(alignment: .bottom) { if !isLast { Rectangle().fill(palette.line).frame(height: 1) } }
            .clipShape(.rect(cornerRadii: corners))
    }
}

// MARK: What there is to say

/// An icon, what happened and what to do about it, at the middle of a screen.
struct StatusPage<Actions: View>: View {
    let icon: String
    let title: Text
    var details: Text?
    @ViewBuilder let actions: Actions

    init(_ title: LocalizedStringKey, icon: String, _ details: LocalizedStringKey? = nil, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.init(Text(title), icon: icon, details.map { Text($0) }, actions: actions)
    }

    init(_ title: Text, icon: String, _ details: Text? = nil, @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        (self.title, self.icon, self.details, self.actions) = (title, icon, details, actions())
    }

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: 76)).opacity(0.5).padding(.bottom, 18).accessibilityHidden(true)
            title.font(.system(size: 26, weight: .heavy)).accessibilityAddTraits(.isHeader)
            details?.textSelection(.enabled)
            HStack(spacing: 12) { actions }.padding(.top, 18)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: 520)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// While something loads.
struct LoadingPage: View {
    var body: some View { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
}

/// A sheet: its name, the button that closes it, and what it has.
struct Dialog<Content: View>: View {
    let title: Text
    let width: CGFloat
    var height: CGFloat?
    @ViewBuilder let content: Content
    @AppStorage(Palette.key) private var palette = Palette.Name.system
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            title.font(.strong).lineLimit(1).padding(.horizontal, 48).frame(maxWidth: .infinity).frame(height: headerHeight)
                .accessibilityAddTraits(.isHeader)
                .overlay(alignment: .trailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly).buttonStyle(FlatButton(isOn: true, isRound: true))
                        .scaleEffect(0.75).keyboardShortcut(.cancelAction).help("Close").padding(.trailing, 6)
                }
            VStack(alignment: .leading, spacing: 14) { content }.padding([.horizontal, .bottom], 18).padding(.top, 4)
                .frame(maxHeight: height == nil ? nil : .infinity, alignment: .top)
        }
        .frame(width: width, height: height)
        .themed(palette.colors)
        .presentationBackground(palette.colors.popover)
    }
}

// MARK: Layouts

/// As many to a line as fit.
struct Flow: Layout {
    var spacing = 6.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity, frames = frames(subviews, width)
        return CGSize(width: width.isFinite ? width : frames.map(\.maxX).max() ?? 0, height: frames.last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, frame) in zip(subviews, frames(subviews, bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(_ subviews: Subviews, _ width: CGFloat) -> [CGRect] {
        var origin = CGPoint.zero, height = 0.0
        return subviews.map { view in
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if origin.x > 0, origin.x + size.width > width { origin = CGPoint(x: 0, y: origin.y + height + spacing); height = 0 }
            defer { origin.x += size.width + spacing }
            height = max(height, size.height)
            return CGRect(origin: origin, size: size)
        }
    }
}

/// Three views in a line: the second at the middle of it all, unless the others leave it no room there.
struct Centered: Layout {
    var spacing = 8.0

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        return CGSize(width: proposal.width ?? sizes.map(\.width).reduce(0, +), height: proposal.height ?? sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let start = subviews[0].sizeThatFits(.unspecified).width
        // The last one gets smaller before the title does.
        let title = subviews[1].sizeThatFits(.unspecified).width, least = subviews[2].sizeThatFits(.zero).width
        let end = min(subviews[2].sizeThatFits(.unspecified).width, max(least, bounds.width - start - title - 2 * spacing))
        let left = start > 0 ? start + spacing : 0, right = bounds.width - (end > 0 ? end + spacing : 0)
        let middle = min(title, max(0, right - left))
        let x = min(max((bounds.width - middle) / 2, left), max(left, right - middle))
        for (view, x, width) in [(subviews[0], 0, start), (subviews[1], x, middle), (subviews[2], bounds.width - end, end)] {
            view.place(at: CGPoint(x: bounds.minX + x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
        }
    }
}
