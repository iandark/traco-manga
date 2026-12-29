import Accelerate
import CoreGraphics
import Foundation
import ImageIO
import IOSurface

/// Decoded pages, in memory that the app shows without another copy.
enum Pixels {
    /// Largest image file read, the same as an extracted one.
    static let maxFile = 256 << 20

    static func image(_ file: FileHandle, covering target: CGSize? = nil) throws -> IOSurface {
        guard let size = try? file.seekToEnd(), size > 0 else { throw DecoderError.damaged }
        if size > maxFile { throw DecoderError.tooBig }
        try file.seek(toOffset: 0)
        guard let data = try file.readToEnd(), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Double,
              let height = properties[kCGImagePropertyPixelHeight] as? Double, width >= 1, height >= 1
        else { throw DecoderError.damaged }
        var scale = min(1, Double(maxPageWidth) / width, Double(maxPageHeight) / height)
        if let target { scale = min(scale, max(target.width / width, target.height / height)) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int((max(width, height) * scale).rounded(.up))),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { throw DecoderError.damaged }
        return try surface(width: image.width, height: image.height) { pixels, bytesPerRow in
            guard let context = CGContext(
                data: pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: sRGB, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            else { return false }
            let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.setFillColor(.white)   // Under transparent pages.
            context.fill(bounds)
            context.draw(image, in: bounds)
            return true
        }
    }

    /// Copies RGBA pixels, as hayro makes them.
    static func rgba(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) throws -> IOSurface {
        try surface(width: width, height: height) { target, bytesPerRow in
            var from = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: pixels), height: vImagePixelCount(height),
                                     width: vImagePixelCount(width), rowBytes: width * 4)
            var to = vImage_Buffer(data: target, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: bytesPerRow)
            return vImagePermuteChannels_ARGB8888(&from, &to, [2, 1, 0, 3], vImage_Flags(kvImageNoFlags)) == kvImageNoError
        }
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    private static func surface(width: Int, height: Int, draw: (UnsafeMutableRawPointer, Int) -> Bool) throws -> IOSurface {
        guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                                   .pixelFormat: kCVPixelFormatType_32BGRA]) else { throw DecoderError.stopped }
        // Without it, the colors would be the ones of the screen, too vivid on a wide gamut one.
        IOSurfaceSetValue(surface, kIOSurfaceColorSpace, CGColorSpace.sRGB)
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard draw(surface.baseAddress, surface.bytesPerRow) else { throw DecoderError.stopped }
        return surface
    }
}
