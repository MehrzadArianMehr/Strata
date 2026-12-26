import CoreGraphics
import Foundation

/// Puts layers on top of each other, for formats that store no picture of the
/// whole. Close to what the app shows, but without its rarer blend modes.
struct Canvas {
    private let context: CGContext, scale: Double, height: Double, isPixelArt: Bool

    /// Large images are made smaller at once, tiny ones larger.
    init?(_ width: Int, _ height: Int) {
        guard width > 0, height > 0, width <= 100_000, height <= 100_000 else { return nil }
        let ratio = Double(Preview.side) / Double(max(width, height))
        scale = ratio > 1 ? ratio.rounded(.down) : ratio
        isPixelArt = ratio > 1
        self.height = Double(height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(data: nil, width: max(1, Int(Double(width) * scale)), height: max(1, Int(Double(height) * scale)), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        self.context = context
        context.interpolationQuality = isPixelArt ? .none : .medium
    }

    /// `pixels` are red, green, blue and alpha, from the top left on.
    func draw(_ pixels: Data, _ width: Int, _ height: Int, x: Int, y: Int, opacity: Double, blend: String = "normal") {
        guard width > 0, height > 0, pixels.count >= width * height * 4, abs(x) < 1 << 24, abs(y) < 1 << 24, let provider = CGDataProvider(data: pixels as CFData), let space = context.colorSpace,
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil, shouldInterpolate: !isPixelArt, intent: .defaultIntent) else { return }
        context.setAlpha(max(0, min(1, opacity)))
        context.setBlendMode(Self.modes[blend] ?? .normal)
        context.draw(image, in: CGRect(x: Double(x) * scale, y: (self.height - Double(y) - Double(height)) * scale, width: Double(width) * scale, height: Double(height) * scale))
    }

    var picture: Data? { context.makeImage().flatMap(Preview.encode) }

    private static let modes: [String: CGBlendMode] = [
        "multiply": .multiply, "screen": .screen, "overlay": .overlay, "darken": .darken, "darken only": .darken, "lighten": .lighten, "lighten only": .lighten, "dodge": .colorDodge, "color dodge": .colorDodge, "burn": .colorBurn, "color burn": .colorBurn,
        "hard light": .hardLight, "soft light": .softLight, "difference": .difference, "exclusion": .exclusion, "hue": .hue, "saturation": .saturation, "color": .color, "luminosity": .luminosity, "addition": .plusLighter,
    ]
}
