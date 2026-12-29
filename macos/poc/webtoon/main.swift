// Continuous reading in AppKit: NSScrollView with one layer per page, images only near the screen.
// Scrolls by itself and prints dropped frames, memory and jumps. usage: webtoon WORK_DIR image|surface wide|narrow
import AppKit
import ImageIO
import IOSurface
import UniformTypeIdentifiers

let useSurface = CommandLine.arguments[2] == "surface"
/// Screens kept above and below: those of Linux, or only a little more than what is loaded.
let (keepAbove, keepBelow): (CGFloat, CGFloat) = CommandLine.arguments[3] == "wide" ? (4, 6) : (1, 3)
let pageCount = 120, columnWidth: CGFloat = 760
let work = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("pages")

/// Pages of 1600 px with detail, like scanned comics, of different heights.
func makePages() {
    try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    DispatchQueue.concurrentPerform(iterations: pageCount) { index in
        let url = work.appendingPathComponent("\(index).jpg")
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let width = 1600, height = [1200, 2400, 3600, 6000][index % 4]
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var seed = UInt32(index + 1)
        for y in 0..<height { for x in 0..<width {
            seed = seed &* 1664525 &+ 1013904223
            let base = (x / 40 + y / 40 + index) % 7 * 32
            for c in 0..<3 { pixels[(y * width + x) * 4 + c] = UInt8(min(255, base + c * 10 + Int(seed >> 28))) }
        } }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let output = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(output, context.makeImage()!, nil)
        CGImageDestinationFinalize(output)
    }
}

/// The image drawn in memory that the window server shows without a copy.
func surface(_ image: CGImage) -> IOSurface? {
    guard let surface = IOSurface(properties: [.width: image.width, .height: image.height, .bytesPerElement: 4,
                                               .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
    surface.lock(options: [], seed: nil)
    defer { surface.unlock(options: [], seed: nil) }
    let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
    guard let context = CGContext(data: surface.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                                  bytesPerRow: surface.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: info) else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return surface
}

func footprint() -> Int {
    var info = rusage_info_v4()
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
    }
    return Int(info.ri_phys_footprint >> 20)
}

final class Column: NSView {
    override var isFlipped: Bool { true }
}

@MainActor final class Reader: NSObject {
    enum State { case empty, loading, full }
    let scroll = NSScrollView(), column = Column()
    var layers: [CALayer] = [], heights = [CGFloat](repeating: columnWidth * 1.5, count: pageCount)
    var tops = [CGFloat](repeating: 0, count: pageCount + 1)
    var states = [State](repeating: .empty, count: pageCount), known = Set<Int>()
    let queue = OperationQueue()
    var largestJump: CGFloat = 0, corrections = 0, blankFrames = 0

    override init() {
        super.init()
        queue.maxConcurrentOperationCount = 3
        queue.qualityOfService = .userInitiated
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .black
        column.wantsLayer = true
        for _ in 0..<pageCount {
            let layer = CALayer()
            layer.backgroundColor = NSColor.darkGray.cgColor
            layer.actions = ["contents": NSNull(), "position": NSNull(), "bounds": NSNull()]
            column.layer!.addSublayer(layer)
            layers.append(layer)
        }
        scroll.documentView = column
        layout()
    }

    var offset: CGFloat { scroll.contentView.bounds.minY }
    var screen: CGFloat { scroll.contentView.bounds.height }
    func page(at y: CGFloat) -> Int { max(0, (tops.firstIndex { $0 > y } ?? pageCount) - 1) }

    func move(to y: CGFloat) {
        scroll.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), tops[pageCount] - screen)))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    /// Places the pages, keeping the one on the screen where it is.
    func layout() {
        let anchor = page(at: offset), inside = offset - tops[anchor]
        for i in 0..<pageCount { tops[i + 1] = tops[i] + heights[i] }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        column.frame = NSRect(x: 0, y: 0, width: columnWidth, height: tops[pageCount])
        for i in 0..<pageCount { layers[i].frame = CGRect(x: 0, y: tops[i], width: columnWidth, height: heights[i]) }
        if screen > 0 {
            move(to: tops[anchor] + inside)
            largestJump = max(largestJump, abs(offset - tops[anchor] - inside))
        }
        CATransaction.commit()
    }

    /// Loads from half a screen above to 2.5 below, and frees beyond what is kept.
    func update() {
        let y = offset, h = screen
        for i in 0..<pageCount {
            let near = tops[i + 1] > y - 0.5 * h && tops[i] < y + 2.5 * h
            let far = tops[i + 1] < y - keepAbove * h || tops[i] > y + keepBelow * h
            if near && states[i] == .empty { load(i) }
            if far && states[i] == .full { layers[i].contents = nil; states[i] = .empty }
        }
        if states[page(at: y + h / 2)] != .full { blankFrames += 1 }
    }

    func load(_ i: Int) {
        states[i] = .loading
        let url = work.appendingPathComponent("\(i).jpg")
        queue.addOperation {
            let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
            let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as! [CFString: Any]
            let (width, height) = (size[kCGImagePropertyPixelWidth] as! CGFloat, size[kCGImagePropertyPixelHeight] as! CGFloat)
            let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(1, height / width) * columnWidth * 2)] as CFDictionary)
            let contents: Any? = useSurface ? image.flatMap(surface) : image
            DispatchQueue.main.async { MainActor.assumeIsolated { self.show(i, contents, columnWidth * height / width) } }
        }
    }

    func show(_ i: Int, _ image: Any?, _ height: CGFloat) {
        states[i] = .full
        layers[i].contents = image
        if known.insert(i).inserted, abs(heights[i] - height) > 0.5 {
            heights[i] = height
            corrections += 1
            layout()
        }
    }
}

@MainActor final class Delegate: NSObject, NSApplicationDelegate {
    let reader = Reader()
    var window: NSWindow!, link: CADisplayLink!
    var last = 0.0, phase = 0, phaseStart = 0.0, gaps: [Double] = [], work: [Double] = [], peak = 0
    // (name, points per second; 0 = jumps), seconds
    let phases: [(String, CGFloat, Double)] = [("leitura, 600 pt/s", 600, 6), ("rápida, 4000 pt/s", 4000, 8),
                                               ("volta, -4000 pt/s", -4000, 6), ("saltos a cada 0,5 s", 0, 6)]

    func applicationDidFinishLaunching(_: Notification) {
        window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: columnWidth, height: 900),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Teste de rolagem do Traçô"
        window.contentView = reader.scroll
        window.orderFrontRegardless()
        reader.move(to: 0)
        reader.update()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated {
            self.link = self.reader.scroll.displayLink(target: self, selector: #selector(self.tick))
            // Without this, a static-looking window may be refreshed at a lower rate.
            self.link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            self.link.add(to: .main, forMode: .common)
        } }
    }

    @objc func tick(_ link: CADisplayLink) {
        let now = link.timestamp, started = CACurrentMediaTime()
        defer { last = now }
        guard last > 0 else { phaseStart = now; return }
        gaps.append(now - last)
        let (_, speed, seconds) = phases[phase]
        if speed != 0 {
            reader.move(to: reader.offset + speed * (now - last))
        } else if Int((now - phaseStart) * 2) != Int((last - phaseStart) * 2) {
            reader.move(to: CGFloat((gaps.count * 7919) % 100) / 100 * reader.tops[pageCount])
        }
        reader.update()
        work.append((CACurrentMediaTime() - started) * 1000)
        peak = max(peak, footprint())
        if now - phaseStart > seconds { finish(now, link) }
    }

    func finish(_ now: Double, _ link: CADisplayLink) {
        let frame = gaps.sorted()[gaps.count / 2]
        let dropped = gaps.map { max(0, Int(($0 / frame).rounded()) - 1) }.reduce(0, +)
        let sorted = work.sorted()
        print(String(format: "%@: %.0f Hz, %d quadros, %d perdidos (maior intervalo %.1f ms), trabalho p99 %.2f ms, "
                     + "página ainda vazia em %d quadros, pico %d MiB", phases[phase].0, 1 / frame, gaps.count, dropped,
                     gaps.max()! * 1000, sorted[sorted.count * 99 / 100], reader.blankFrames, peak))
        (gaps, work, peak, reader.blankFrames) = ([], [], 0, 0)
        phase += 1
        phaseStart = now
        if phase == phases.count {
            link.invalidate()
            print(String(format: "alturas corrigidas: %d; maior salto da página visível: %.2f pt", reader.corrections, reader.largestJump))
            let held = reader.layers.compactMap { $0.contents as? IOSurface }.map(\.allocationSize).reduce(0, +)
            print("imagens mantidas no fim: \(reader.states.filter { $0 == .full }.count), \(held >> 20) MiB em IOSurface")
            print("oculta: \(!window.occlusionState.contains(.visible)), escala \(window.backingScaleFactor)")
            exit(0)
        }
    }
}

setvbuf(stdout, nil, _IONBF, 0)
makePages()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { Delegate() }
app.delegate = delegate
app.run()
