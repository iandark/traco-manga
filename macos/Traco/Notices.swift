import AppKit
import SwiftUI

/// A short text that goes away by itself.
@MainActor @Observable final class Notices {
    private(set) var text: String?
    @ObservationIgnored private var timer: Task<Void, Never>?

    func show(_ text: String) {
        self.text = text
        Self.announce(text)
        timer?.cancel()
        timer = Task { [weak self] in
            // Longer texts stay longer.
            try? await Task.sleep(for: .seconds(max(2, Double(text.count) / 15)))
            if !Task.isCancelled { self?.text = nil }
        }
    }

    static func announce(_ text: String) {
        guard NSWorkspace.shared.isVoiceOverEnabled else { return }
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}

struct NoticeView: View {
    let notices: Notices
    @Environment(\.palette) private var palette

    var body: some View {
        ZStack {
            if let text = notices.text {
                Text(verbatim: text).font(.strong).multilineTextAlignment(.center).padding(.horizontal, 20).padding(.vertical, 11)
                    .background(palette.popover, in: .rect(cornerRadius: 21)).shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: notices.text)
        .allowsHitTesting(false)
    }
}
