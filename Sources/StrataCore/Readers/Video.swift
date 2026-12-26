import Foundation

extension Readers {
    static let video: [String: Reader] = [
        "premiere": Premiere.read,
        "after-effects": AfterEffects.read,
        "resolve": Resolve.read,
        "resolve-library": Resolve.library,
        "final-cut": FinalCut.read,
        "final-cut-library": FinalCut.library,
        "motion": Motion.read,
        "capcut": CapCut.read,
    ]

    /// A small file next to the project, such as its cover picture.
    static func beside(_ source: Source, _ name: String) -> Data? {
        let place = source.original.deletingLastPathComponent().appending(path: name)
        guard let size = try? place.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0, size < 32 << 20 else { return nil }
        return try? Data(contentsOf: place)
    }

    /// Text of any length as a name: one line, not too long.
    static func line(_ text: String, limit: Int = 80) -> String {
        let line = text.prefix(limit * 4).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit).trimmingCharacters(in: .whitespaces) + "…" : line
    }

    /// "#FF8000" from shares between 0 and 1.
    static func color(_ red: Double, _ green: Double, _ blue: Double) -> String {
        "#" + [red, green, blue].map { String(format: "%02X", Int((min(1, max(0, $0.isNaN ? 0 : $0)) * 255).rounded())) }.joined()
    }
}
