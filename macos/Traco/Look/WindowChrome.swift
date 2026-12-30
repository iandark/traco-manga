import AppKit
import SwiftUI

/// The height of what stands for the header bar of the Linux app, which here is drawn by each screen.
let headerHeight = 42.0
/// What the buttons of the window take of it.
let windowButtonsWidth = 78.0

/// The window without a title bar of its own: what is inside goes to its top, and only its buttons stay.
struct WindowChrome: NSViewRepresentable {
    /// Said by VoiceOver and in the menus, and not shown.
    let title: String
    let background: NSColor
    /// They would be over the page.
    let showsButtons: Bool

    func makeNSView(context: Context) -> ChromeView { ChromeView() }

    func updateNSView(_ view: ChromeView, context: Context) {
        view.title = title
        view.background = background
        view.showsButtons = showsButtons
    }

    final class ChromeView: NSView {
        var title = "" { didSet { if title != oldValue { window?.title = title } } }
        var background = NSColor.windowBackgroundColor { didSet { window?.backgroundColor = background } }
        var showsButtons = true { didSet { if showsButtons != oldValue { fadeButtons() } } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.backgroundColor = background
            window.title = title
            setToolbar(!window.styleMask.contains(.fullScreen))
            // In full screen, an empty toolbar would be a strip over the page.
            for (name, isShown) in [(NSWindow.willEnterFullScreenNotification, false), (NSWindow.didExitFullScreenNotification, true)] {
                NotificationCenter.default.addObserver(self, selector: isShown ? #selector(leftFullScreen) : #selector(entersFullScreen), name: name, object: window)
            }
        }

        @objc private func entersFullScreen() { setToolbar(false) }
        @objc private func leftFullScreen() { setToolbar(true) }

        /// An empty one makes the title bar as high as the header, with the buttons at its middle.
        private func setToolbar(_ isShown: Bool) {
            window?.toolbar = isShown ? NSToolbar() : nil
            window?.toolbarStyle = .unifiedCompact
        }

        private func fadeButtons() {
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = window?.standardWindowButton(kind) else { continue }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.2
                    button.animator().alphaValue = showsButtons ? 1 : 0
                }
            }
        }
    }
}

/// The empty space of a header: moves the window, and a double click does what the system says it does.
struct WindowHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { HandleView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class HandleView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard event.clickCount == 2 else { window?.performDrag(with: event); return }
            switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
            case "None": break
            case "Minimize": window?.performMiniaturize(nil)
            default: window?.performZoom(nil)
            }
        }
    }
}
