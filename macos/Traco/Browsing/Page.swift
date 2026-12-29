import SwiftUI

extension EnvironmentValues {
    /// Shows the sidebar, in a window too narrow for it to be always there; nil when it is.
    @Entry var sidebar: Binding<Bool>?
}

/// A screen of the window: its header, which moves the window, and what it shows.
struct Page<Center: View, Buttons: View, Content: View>: View {
    let model: AppModel
    @ViewBuilder let center: Center
    @ViewBuilder let buttons: Buttons
    @ViewBuilder let content: Content
    @Environment(\.sidebar) private var sidebar

    var body: some View {
        VStack(spacing: 0) {
            Centered {
                HStack(spacing: 6) {
                    if let sidebar { IconButton("Show menu", "sidebar.left", isOn: sidebar.wrappedValue) { sidebar.wrappedValue.toggle() } }
                    if !model.path(of: model.section).isEmpty {
                        IconButton("Back", "chevron.left", help: "Back  (⌘[)", action: model.back).keyboardShortcut("[")
                    }
                }
                .padding(.leading, sidebar == nil ? 0 : windowButtonsWidth - 8)
                center
                HStack(spacing: 6) { buttons }
            }
            .padding(.horizontal, 8)
            .frame(height: headerHeight)
            .background { WindowHandle() }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

extension Page where Center == PageTitle {
    init(_ model: AppModel, _ title: Text, _ subtitle: Text? = nil, @ViewBuilder buttons: () -> Buttons = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.init(model: model, center: { PageTitle(title: title, subtitle: subtitle) }, buttons: buttons, content: content)
    }
}

struct PageTitle: View {
    let title: Text
    let subtitle: Text?

    var body: some View {
        VStack(spacing: 0) {
            title.font(.strong).accessibilityAddTraits(.isHeader)
            subtitle?.font(.small).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        // The window moves by it too.
        .allowsHitTesting(false)
    }
}

/// Options at the right of what they change.
struct SidePanel<Content: View, Options: View>: View {
    let isShown: Bool
    @ViewBuilder let content: Content
    @ViewBuilder let options: Options
    @Environment(\.palette) private var palette

    var body: some View {
        HStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if isShown {
                ScrollView { VStack(alignment: .leading, spacing: 24) { options }.padding(14) }
                    .frame(width: 300).background(palette.sidebar).transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .animation(.easeOut(duration: 0.2), value: isShown)
    }
}
