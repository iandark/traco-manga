import CoreGraphics

/// Where the pages of the paged modes go: one, or two that touch at the center like an open book.
enum PageLayout {
    /// Proportion used while the image has not arrived.
    static let unknownRatio: CGFloat = 0.7

    /// `images`: sizes in pixels, from left to right. `scale`: pixels per point of the screen.
    static func frames(_ images: [CGSize?], fit: PageFit, screen: CGSize, scale: CGFloat) -> (content: CGSize, pages: [CGRect]) {
        let ratios = images.map { $0.map { $0.width / max(1, $0.height) } ?? unknownRatio }
        if fit == .page {
            // Each page has its share of the screen, and is as large as fits in it.
            let share = CGSize(width: screen.width / CGFloat(images.count), height: screen.height)
            return (screen, ratios.enumerated().map { index, ratio in
                let height = min(share.height, share.width / ratio), width = height * ratio
                let x = images.count == 1 ? (share.width - width) / 2 : index == 0 ? share.width - width : share.width
                return CGRect(x: x, y: (share.height - height) / 2, width: width, height: height)
            })
        }
        let sizes = zip(images, ratios).map { image, ratio in
            switch fit {
            // With the same height, adding up to the width of the screen.
            case .width: CGSize(width: screen.width / ratios.reduce(0, +) * ratio, height: screen.width / ratios.reduce(0, +))
            case .original where image != nil: CGSize(width: image!.width / scale, height: image!.height / scale)
            default: CGSize(width: screen.height * ratio, height: screen.height)
            }
        }
        let total = sizes.map(\.width).reduce(0, +)
        let content = CGSize(width: max(screen.width, total), height: max(screen.height, sizes.map(\.height).max() ?? 0))
        var x = (content.width - total) / 2
        return (content, sizes.map { size in
            defer { x += size.width }
            return CGRect(x: x, y: (content.height - size.height) / 2, width: size.width, height: size.height)
        })
    }
}
