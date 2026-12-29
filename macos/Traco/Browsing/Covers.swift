import CoreGraphics
import IOSurface
import SwiftUI

/// Covers, reduced to the size in which they are shown.
@MainActor enum Covers {
    /// Larger than a card and than the one of the details on a Retina screen.
    static let size = CGSize(width: 240, height: 360)

    private static let decoder = DecoderClient()
    private static let turnstile = Turnstile(8, newestFirst: true)
    private static let cache = {
        let cache = NSCache<NSString, CGImage>()
        cache.totalCostLimit = 128 << 20
        return cache
    }()

    static func cached(_ path: String, _ api: API) -> CGImage? { cache.object(forKey: key(path, api)) }

    static func load(_ path: String, _ api: API) async throws -> CGImage {
        if let image = cached(path, api) { return image }
        let file = try await turnstile.file(path, api)
        let surface = try await decoder.cover(file, width: Int(size.width) * 2, height: Int(size.height) * 2)
        guard let image = await copy(surface) else { throw DecoderError.damaged }
        cache.setObject(image, forKey: key(path, api), cost: image.bytesPerRow * image.height)
        return image
    }

    private static func key(_ path: String, _ api: API) -> NSString { (api.base + path) as NSString }

    /// Out of the memory of the service, which is not freed by the cache under pressure.
    @concurrent private static func copy(_ surface: IOSurface) async -> CGImage? {
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        return CGContext(data: surface.baseAddress, width: surface.width, height: surface.height, bitsPerComponent: 8,
                         bytesPerRow: surface.bytesPerRow, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                         bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)?.makeImage()
    }
}

/// A cover, that fills the space of a page.
struct CoverView: View {
    let path: String
    let api: API?
    @State private var image: CGImage?
    @State private var hasFailed = false

    var body: some View {
        Rectangle().fill(.quaternary).aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFill()
                } else if hasFailed {
                    Image(systemName: "photo").font(.title).foregroundStyle(.secondary)
                }
            }
            .clipShape(.rect(cornerRadius: 8))
            .accessibilityHidden(true)
            .task(id: (api?.base ?? "") + path) {
                guard let api else { return }
                hasFailed = false
                do { image = try await Covers.load(path, api) } catch { hasFailed = !Task.isCancelled && image == nil }
            }
    }
}
