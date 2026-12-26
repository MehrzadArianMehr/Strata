import CoreGraphics
import Foundation

/// Turns the ways old and odd formats store a small picture into one that
/// macOS can open.
enum Picture {
    /// Red, green, blue and alpha of 8 bits each, row by row.
    static func fromPixels(_ pixels: Data, _ width: Int, _ height: Int, isUpsideDown: Bool = false) -> Data? {
        guard width > 0, height > 0, width <= 16_384, height <= 16_384, pixels.count >= width * height * 4 else { return nil }
        var rows = pixels
        if isUpsideDown {
            let row = width * 4, base = pixels.startIndex
            rows = Data(capacity: row * height)
            for index in (0..<height).reversed() { rows.append(pixels[(base + index * row)..<(base + (index + 1) * row)]) }
        }
        guard let provider = CGDataProvider(data: rows as CFData), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent).flatMap(Preview.encode)
    }

    /// A picture somewhere in the content: PNG, JPEG or a Windows bitmap,
    /// alone or inside a metafile.
    static func find(in bytes: Bytes) -> Data? {
        withExtendedLifetime(bytes) {
            let buffer = bytes.buffer, last = min(bytes.count - 8, 1 << 20)
            guard last > 0 else { return nil }
            for place in 0..<last {
                switch buffer[place] {
                case 0x89 where buffer[place + 1] == 0x50 && buffer[place + 2] == 0x4e && buffer[place + 3] == 0x47: return try? bytes.from(place).data
                case 0xff where buffer[place + 1] == 0xd8 && buffer[place + 2] == 0xff: return try? bytes.from(place).data
                case 40 where buffer[place + 1] == 0 && buffer[place + 2] == 0 && buffer[place + 3] == 0: if let content = try? bytes.from(place), let picture = fromBitmap(content) { return picture }
                default: break
                }
            }
            return nil
        }
    }

    /// A Windows bitmap without the header that files have.
    static func fromBitmap(_ bytes: Bytes) -> Data? {
        guard let head = try? bytes.le32(0), head >= 40, head <= 124, let width = try? bytes.le32(4), let height = try? Int(bytes.integer(8, as: Int32.self, big: false)).magnitude, let planes = try? bytes.le16(12), let bits = try? bytes.le16(14),
              let packing = try? bytes.le32(16), let used = try? bytes.le32(32), planes == 1, [1, 4, 8, 16, 24, 32].contains(bits), width > 0, height > 0, width <= 8192, height <= 8192, packing <= 3, used <= 256 else { return nil }
        let colors = bits <= 8 ? (used == 0 ? 1 << bits : used) * 4 : packing == 3 && head == 40 ? 12 : 0, start = head + colors
        let size = packing == 0 || packing == 3 ? (width * bits + 31) / 32 * 4 * Int(height) : (try? bytes.le32(20)) ?? 0
        guard size > 0, let content = try? bytes.slice(0, start + size) else { return nil }
        var file = Data("BM".utf8)
        for number in [UInt32(14 + start + size), 0, UInt32(14 + start)] { withUnsafeBytes(of: number.littleEndian) { file.append(contentsOf: $0) } }
        return file + content.data
    }
}
