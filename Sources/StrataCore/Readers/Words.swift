import Foundation

/// Cuts text into words. What is in quotes is one word.
struct Words {
    struct Word {
        let text: String, isQuoted: Bool
        /// Where the text goes on behind it.
        let end: Int

        func `is`(_ other: String) -> Bool { !isQuoted && text == other }
    }

    private let text: UnsafeRawBufferPointer
    private(set) var place: Int
    let end: Int
    /// Whether brackets are words of their own.
    private let splitsBrackets: Bool

    /// The buffer must stay alive as long as this does.
    init(_ text: UnsafeRawBufferPointer, from start: Int = 0, to end: Int? = nil, splitsBrackets: Bool = false) {
        (self.text, place, self.end, self.splitsBrackets) = (text, start, end ?? text.count, splitsBrackets)
    }

    private static func isBracket(_ letter: UInt8) -> Bool { [40, 41, 91, 93, 123, 125].contains(letter) }

    func peek() -> Word? {
        var copy = self
        return copy.next()
    }

    mutating func next() -> Word? {
        while place < end, text[place] <= 32 { place += 1 }
        guard place < end else { return nil }
        let start = place, first = text[place]
        if first == UInt8(ascii: "\"") {
            place += 1
            var letters: [UInt8] = []
            while place < end, text[place] != UInt8(ascii: "\"") {
                if text[place] == UInt8(ascii: "\\"), place + 1 < end {
                    place += 1
                    letters.append(text[place] == UInt8(ascii: "n") ? 10 : text[place] == UInt8(ascii: "t") ? 9 : text[place])
                } else { letters.append(text[place]) }
                place += 1
            }
            place = min(place + 1, end)
            return Word(text: String(decoding: letters, as: UTF8.self), isQuoted: true, end: place)
        }
        place += 1
        if !splitsBrackets || !Self.isBracket(first) {
            while place < end, text[place] > 32, !splitsBrackets || !Self.isBracket(text[place]) && text[place] != UInt8(ascii: "\"") { place += 1 }
        }
        return Word(text: String(decoding: text[start..<place], as: UTF8.self), isQuoted: false, end: place)
    }

    mutating func skip(to place: Int) { self.place = max(place, self.place) }

    /// The next words, at most `limit`.
    mutating func rest(limit: Int = 64) -> [Word] {
        var words: [Word] = []
        while words.count < limit, let word = next() { words.append(word) }
        return words
    }
}

/// "renderLevels" and "render_levels" become "Render levels".
func readable(_ name: String) -> String {
    var result = "", last: Character = "A"
    for letter in name {
        if letter == "_" || letter == "-" { result.append(" ") } else if letter.isUppercase, last.isLowercase { result += " \(letter.lowercased())" } else { result.append(letter) }
        last = letter
    }
    return result.prefix(1).uppercased() + result.dropFirst()
}
