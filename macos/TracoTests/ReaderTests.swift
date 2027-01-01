import AppKit
import SwiftUI
import Testing
@testable import Traco

private final class BundleToken {}

extension ServiceTests {
    /// The reader with real files, the service and a window outside the screen.
    @MainActor struct ReaderTests {
        private let defaults: UserDefaults
        private var preferences: Preferences { Preferences(defaults: defaults) }

        init() {
            defaults = UserDefaults(suiteName: "reader-tests")!
            defaults.removePersistentDomain(forName: "reader-tests")
        }

        /// A folder of narrow pages, wide where asked, and the reader open on it.
        private func withReader(pages: Int = 6, wide: Set<Int> = [], height: Int = 60,
                                _ test: @MainActor (Reader, PageScrollView) async throws -> Void) async throws {
            let folder = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            for page in 0..<pages {
                let size = wide.contains(page) ? (80, 40) : (40, height)
                let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size.0, pixelsHigh: size.1, bitsPerSample: 8,
                                             samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                             bytesPerRow: 0, bitsPerPixel: 0)
                try #require(image?.representation(using: .png, properties: [:])).write(to: folder.appending(component: "\(page).png"))
            }
            let reader = Reader(book: try await Book.open(folder), path: "book", preferences: preferences) {}
            defer { reader.end() }
            let canvas = reader.mode == .webtoon ? WebtoonCanvas(reader) : PagedCanvas(reader)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = canvas
            try await loaded(reader)
            try await test(reader, canvas)
        }

        private func loaded(_ reader: Reader) async throws {
            for _ in 0..<500 where reader.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            // The neighbors too: they decide the pairs.
            try await Task.sleep(for: .milliseconds(100))
            #expect(!reader.isLoading)
        }

        private func press(_ reader: Reader, _ text: String, _ code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) -> Bool {
            reader.press(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                                          characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)!)
        }

        private func key(_ code: Int) -> String { String(UnicodeScalar(UInt32(code))!) }

        @Test func keysTurnPages() async throws {
            try await withReader { reader, _ in
                #expect(press(reader, key(NSRightArrowFunctionKey)))
                #expect(reader.current == 1)
                #expect(press(reader, " "))
                #expect(press(reader, "j"))
                #expect(reader.current == 3)
                #expect(press(reader, key(NSLeftArrowFunctionKey)))
                #expect(reader.current == 2)
                #expect(press(reader, key(NSEndFunctionKey)))
                #expect(reader.current == 5)
                #expect(press(reader, "l"))
                #expect(reader.current == 5 && reader.notices.text != nil)
                #expect(press(reader, key(NSHomeFunctionKey)))
                #expect(reader.current == 0)
                // From right to left, the left side goes forward, but the space always does.
                reader.direction = .rightToLeft
                #expect(press(reader, key(NSLeftArrowFunctionKey)))
                #expect(press(reader, " "))
                #expect(reader.current == 2)
                #expect(!press(reader, "l", 0, .command) && !press(reader, "x"))
                #expect(reader.current == 2)
            }
        }

        @Test func pairsAndWidePages() async throws {
            preferences.mode = .double
            try await withReader(wide: [3]) { reader, _ in
                var seen = [reader.pagesOnScreen]
                for _ in 0..<3 {
                    reader.next()
                    try await loaded(reader)
                    seen.append(reader.pagesOnScreen)
                }
                #expect(seen == [0...0, 1...2, 3...3, 4...5])
                for _ in 0..<3 { reader.previous() }
                #expect(reader.pagesOnScreen == 0...0)
            }
        }

        @Test func pageAndPreferencesAreRemembered() async throws {
            try await withReader { reader, _ in
                reader.go(to: 4)
                reader.fit = .width
                reader.direction = .rightToLeft
            }
            try await withReader { reader, _ in
                #expect(reader.current == 4 && reader.fit == .width && reader.direction == .rightToLeft)
            }
            // The file has fewer pages now.
            try await withReader(pages: 2) { reader, _ in #expect(reader.current == 1) }
        }

        /// A page taller than the screen scrolls to its end before turning, and the next starts at the top.
        @Test func tallPagesScrollFirst() async throws {
            preferences.fit = .width
            try await withReader { reader, canvas in
                #expect(canvas.pages.frame.height == 900)
                #expect(press(reader, " "))
                #expect(reader.current == 0 && canvas.contentView.bounds.minY == 340)
                #expect(press(reader, " "))
                #expect(reader.current == 0 && canvas.contentView.bounds.minY == 500)
                #expect(press(reader, " "))
                #expect(reader.current == 1 && canvas.contentView.bounds.minY == 0)
            }
        }

        @Test func imagesFarFromThePageAreFreed() async throws {
            try await withReader(pages: 30) { reader, _ in
                reader.go(to: 20)
                try await loaded(reader)
                #expect(Set(reader.images.keys) == Set(18...25))
            }
        }

        /// Opening the webtoon at a page keeps it, although the images arrive with other heights than
        /// supposed, above and below. Only scrolling changes the page.
        @Test func webtoonKeepsThePage() async throws {
            preferences.mode = .webtoon
            preferences.webtoonWidth = 400
            preferences.setPage(28, of: "book")
            try await withReader(pages: 30, height: 20) { reader, canvas in
                #expect(reader.current == 28 && preferences.page(of: "book") == 28)
                reader.go(to: 10)
                try await loaded(reader)
                #expect(reader.current == 10)
                // Pages 0 to 7 were not near the screen: 600 points each. The others, 200.
                let top = canvas.contentView.bounds.minY
                canvas.setFrameSize(NSSize(width: 600, height: 300))
                reader.zoom(to: 360)
                #expect(reader.current == 10 && canvas.contentView.bounds.minY < top)
                #expect(press(reader, key(NSDownArrowFunctionKey)))
                #expect(press(reader, key(NSDownArrowFunctionKey)))
                #expect(reader.current == 11)
                for _ in 0..<60 where canvas.scroll(by: 1000) {}
                #expect(reader.current == 29)
                #expect(canvas.pages.layer!.sublayers!.count < 15)
            }
        }

        @Test func changingModeKeepsThePage() async throws {
            try await withReader(pages: 10) { reader, _ in
                reader.go(to: 5)
                reader.mode = .webtoon
                let strip = WebtoonCanvas(reader)
                strip.setFrameSize(NSSize(width: 600, height: 400))
                try await loaded(reader)
                #expect(reader.current == 5)
                reader.mode = .single
                _ = PagedCanvas(reader)
                #expect(reader.current == 5)
            }
        }

        /// What was loaded in another mode does not arrive again, and had the height of an unknown page.
        @Test func pagesAlreadyLoadedKeepTheirProportionInTheWebtoon() async throws {
            try await withReader(pages: 4, wide: [0, 2]) { reader, canvas in
                try await wait { reader.images.count == 4 }
                reader.mode = .webtoon
                let strip = WebtoonCanvas(reader)
                canvas.window?.contentView = strip
                strip.setFrameSize(NSSize(width: 600, height: 400))
                let layers = try #require(strip.pages.layer?.sublayers).sorted { $0.frame.minY < $1.frame.minY }
                try #require(layers.count == 4)
                for (page, layer) in layers.enumerated() {
                    #expect(abs(layer.frame.height / layer.frame.width - (page % 2 == 0 ? 0.5 : 1.5)) < 0.01, "page \(page)")
                }
                #expect(reader.current == 0)
            }
        }

        /// What `check_release.py` waits for: a decoded page that no canvas shows is not enough.
        @Test(arguments: [ReadingMode.single, .webtoon]) func aPageIsShownOnlyInAWindow(mode: ReadingMode) async throws {
            preferences.mode = mode
            try await withReader { reader, _ in
                #expect(reader.hasShownPage)
                let hidden = Reader(book: reader.book, path: "hidden", preferences: preferences) {}
                hidden.load([0], keeping: 0...0)
                try await wait { hidden.images[0] != nil }
                #expect(!hidden.hasShownPage)
            }
        }

        /// One page or two are the same canvas, which goes on answering.
        @Test func aSecondPageAppearsAtOnce() async throws {
            try await withReader { reader, canvas in
                reader.go(to: 1)
                try await loaded(reader)
                reader.mode = .double
                #expect(reader.pagesOnScreen == 1...2 && reader.canvas === canvas)
                reader.mode = .single
                #expect(reader.pagesOnScreen == 1...1 && reader.canvas === canvas)
            }
        }

        @Test func clicksOnTheSides() async throws {
            try await withReader { reader, canvas in
                @MainActor func click(_ x: CGFloat) {
                    canvas.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: x, y: 200), modifierFlags: [], timestamp: 0,
                                                            windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!)
                }
                click(550)
                click(550)
                click(50)
                #expect(reader.current == 1)
                let shown = reader.barShown
                click(300)
                #expect(reader.current == 1 && reader.barShown != shown)
            }
        }

        /// A trackpad gesture turns one page, however long, and its momentum none.
        @Test func gesturesTurnOnePage() async throws {
            try await withReader { reader, canvas in
                /// `phase`: 1 began, 2 changed, 4 ended; `momentum`: 2 continues.
                @MainActor func swipe(x: Int32 = 0, y: Int32 = 0, phase: Int64 = 0, momentum: Int64 = 0) throws {
                    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
                    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
                    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
                    canvas.scrollWheel(with: try #require(NSEvent(cgEvent: event)))
                }
                @MainActor func gesture(x: Int32 = 0, y: Int32 = 0) throws {
                    try swipe(x: x, y: y, phase: 1)
                    for _ in 0..<10 { try swipe(x: x, y: y, phase: 2) }
                    try swipe(phase: 4)
                    for _ in 0..<10 { try swipe(x: x, y: y, momentum: 2) }
                }
                try gesture(y: -10)
                #expect(reader.current == 1)
                try gesture(x: -10)
                #expect(reader.current == 2)
                try gesture(x: 10)
                #expect(reader.current == 1)
                reader.direction = .rightToLeft
                try gesture(x: 10)
                #expect(reader.current == 2)

                // Taller than the screen: a gesture only scrolls; from the end of the page, the next one turns.
                reader.fit = .width
                try gesture(y: -100)
                #expect(reader.current == 2 && canvas.contentView.bounds.minY > 0)
                _ = canvas.scroll(by: 10_000)
                try gesture(y: -10)
                #expect(reader.current == 3 && canvas.contentView.bounds.minY == 0)
            }
        }

        /// In the window of the app, the page has the keyboard: on opening, and in each mode.
        @Test func theWindowGivesTheKeyboardToThePage() async throws {
            let model = AppModel(preferences: preferences)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MainView(model: model))
            window.orderFrontRegardless()
            defer { window.close() }
            model.open(try #require(Bundle(for: BundleToken.self).url(forResource: "corpus/order", withExtension: "cbz")))
            for _ in 0..<500 where model.reader == nil { try await Task.sleep(for: .milliseconds(10)) }
            let reader = try #require(model.reader)
            try await loaded(reader)
            #expect(window.firstResponder is PagedCanvas)
            reader.mode = .webtoon
            try await Task.sleep(for: .milliseconds(200))
            #expect(window.firstResponder is WebtoonCanvas)
            model.close()
            #expect(model.reader == nil)
        }

        /// Closing in the middle of opening leaves the app at the start.
        @Test func closingWhileOpening() async throws {
            let model = AppModel(preferences: preferences)
            let file = try #require(Bundle(for: BundleToken.self).url(forResource: "corpus/order", withExtension: "cbz"))
            model.open(file)
            model.close()
            try await Task.sleep(for: .milliseconds(500))
            #expect(model.isBrowsing)
        }
    }
}
