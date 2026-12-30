import CoreGraphics
import IOSurface
import SwiftUI

/// Covers, reduced to the size in which they are shown.
@MainActor enum Covers {
    static let card = CGSize(width: 168, height: 252)
    static let details = CGSize(width: 240, height: 360)
    static let row = CGSize(width: 40, height: 60)

    private static let decoder = DecoderClient()
    private static let turnstile = Turnstile(8, newestFirst: true)
    private static let cache = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 128 << 20
        return cache
    }()

    static func load(_ path: String, _ api: API, _ size: CGSize = card) async throws -> CGImage {
        let key = "\(size.width) \(api.base)\(path)" as NSString
        if let image = cache.object(forKey: key) { return image }
        let file = try await turnstile.file(path, api)
        let surface = try await decoder.cover(file, width: Int(size.width) * 2, height: Int(size.height) * 2)
        guard let image = await copy(surface) else { throw DecoderError.damaged }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    /// Out of the memory of the service, which is not freed by the cache under pressure.
    @concurrent private static func copy(_ surface: IOSurface) async -> CGImage? {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return CGContext(data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8,
                         bytesPerRow: surface.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
    }
}

/// A cover, kept no larger than it is shown.
struct CoverView: View {
    let path: String
    let api: API?
    var size = Covers.card
    @State private var image: CGImage?
    @State private var hasFailed = false
    @State private var isSlow = false

    var body: some View {
        ZStack {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFill()
            } else if hasFailed {
                Image(systemName: "photo").font(.system(size: size.width / 5)).opacity(0.5)
            } else if isSlow {
                ProgressView().controlSize(.small).opacity(0.6)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .accessibilityHidden(true)
        .task(id: (api?.base ?? "") + path) {
            guard let api else { return }
            hasFailed = false
            // Most covers arrive before that, and an indicator in each card that comes on the screen makes scrolling slower.
            let timer = size.width > Covers.row.width ? Task { if (try? await Task.sleep(for: .milliseconds(400))) != nil { isSlow = true } } : nil
            defer { timer?.cancel() }
            do { image = try await Covers.load(path, api, size) } catch { hasFailed = !Task.isCancelled && image == nil }
        }
    }
}

/// The small one of a row.
struct Thumb: View {
    let path: String
    let api: API?
    @Environment(\.palette) private var palette

    var body: some View { CoverView(path: path, api: api, size: Covers.row).background(palette.text.opacity(0.07)).clipShape(.rect(cornerRadius: 6)) }
}

/// The icon of a source, of an extension or of a tracker.
struct IconView: View {
    let path: String?
    let api: API?
    var size = 28.0
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image { Image(decorative: image, scale: 1).resizable().scaledToFit() } else {
                Image(systemName: "puzzlepiece.extension").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: size / 5))
        .accessibilityHidden(true)
        .task(id: path) {
            // Without it, the generic one stays.
            if let api, let path, !path.isEmpty { image = try? await Covers.load(path, api, CGSize(width: size, height: size)) }
        }
    }
}
