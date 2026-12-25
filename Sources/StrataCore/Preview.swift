import AppKit
import ImageIO
import os
import QuickLookThumbnailing

/// Makes the small picture shown beside a version.
public enum Preview {
    static let side = 640

    /// The picture in the project, or the one the Finder would show, or a
    /// drawing of the timeline. JPEG, or PNG when it has see-through parts.
    static func make(_ file: URL, embedded: Data?, info: ProjectInfo?) async -> Data? {
        if let embedded, let picture = scaled(embedded) { return picture }
        if let picture = await quickLook(file) { return encode(picture) }
        return info.flatMap(timeline).flatMap(encode)
    }

    static func scaled(_ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options).flatMap(encode)
    }

    /// Only a real thumbnail: a generic icon says nothing about a version.
    private static func quickLook(_ file: URL) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: side, height: side), scale: 1, representationTypes: .thumbnail)
        return await withCheckedContinuation { continuation in
            let waiting = OSAllocatedUnfairLock<CheckedContinuation<CGImage?, Never>?>(initialState: continuation)
            let finish: @Sendable (CGImage?) -> Void = { picture in
                waiting.withLock { let one = $0; $0 = nil; return one }?.resume(returning: picture)
            }
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { picture, _ in finish(picture?.cgImage) }
            // A broken thumbnail extension must not stop everything else.
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { finish(nil) }
        }
    }

    static func encode(_ image: CGImage) -> Data? {
        let hasAlpha = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo) && isSeeThrough(image)
        let data = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(data, (hasAlpha ? "public.png" : "public.jpeg") as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(target) ? data as Data : nil
    }

    private static func isSeeThrough(_ image: CGImage) -> Bool {
        let size = 64
        var pixels = [UInt8](repeating: 0, count: size * size)
        return pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return buffer.contains { $0 < 250 }
        }
    }

    /// The longest timeline as coloured bars, on no background, so it suits
    /// light and dark windows.
    private static func timeline(_ info: ProjectInfo) -> CGImage? {
        guard let timeline = info.timelines.max(by: { $0.end - $0.start < $1.end - $1.start }), timeline.end > timeline.start else { return nil }
        let lanes = timeline.lanes.filter { !$0.bars.isEmpty }.prefix(24)
        let width = side, height = side * 9 / 16
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let margin = 28.0, row = min(40, (Double(height) - margin * 2) / Double(lanes.count)), gap = min(4, row * 0.2)
        let scale = (Double(width) - margin * 2) / (timeline.end - timeline.start)
        let top = Double(height) / 2 + row * Double(lanes.count) / 2
        for (index, lane) in lanes.enumerated() {
            context.setFillColor(color(index).cgColor)
            for bar in lane.bars {
                let x = margin + (bar.span.start - timeline.start) * scale
                let rect = CGRect(x: x, y: top - row * Double(index + 1) + gap / 2, width: max(2, (bar.span.end - bar.span.start) * scale - 1), height: max(1, row - gap))
                context.addPath(CGPath(roundedRect: rect, cornerWidth: min(4, rect.width / 2, rect.height / 2), cornerHeight: min(4, rect.width / 2, rect.height / 2), transform: nil))
            }
            context.fillPath()
        }
        return context.makeImage()
    }

    /// Lane colours that stay apart from their neighbours.
    public static func color(_ index: Int) -> NSColor {
        let hues = [0.50, 0.58, 0.70, 0.83, 0.95, 0.07, 0.13, 0.36]
        return NSColor(hue: hues[index % hues.count], saturation: 0.62, brightness: 0.80, alpha: 1)
    }
}
