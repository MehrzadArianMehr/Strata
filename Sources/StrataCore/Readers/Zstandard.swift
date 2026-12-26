import Foundation

/// Unpacks Zstandard (RFC 8878), which more and more apps put around their
/// files. Dictionaries are left out: a project file has nobody to ask for one.
enum Zstandard {
    static func isPacked(_ bytes: Bytes) -> Bool {
        guard let sign = try? bytes.le32(0) else { return false }
        return sign == 0xfd2f_b528 || sign & 0xffff_fff0 == 0x184d_2a50
    }

    /// All frames of the file, one after the other.
    static func unpack(_ bytes: Bytes, limit: Int = Inflate.limit) throws -> Data {
        guard isPacked(bytes) else { throw ReadError.damaged("not Zstandard") }
        let unpacker = ZstandardUnpacker(limit: limit)
        var place = 0
        while place < bytes.count {
            let sign = try bytes.le32(place)
            if sign & 0xffff_fff0 == 0x184d_2a50 { place += 8 + (try bytes.le32(place + 4)); continue }
            guard sign == 0xfd2f_b528 else { throw ReadError.damaged("Zstandard frame") }
            place = try unpacker.frame(bytes, place + 4)
        }
        guard place == bytes.count else { throw ReadError.truncated }
        return unpacker.finish()
    }
}

/// Holds the output and what blocks of one frame hand on to the next.
private final class ZstandardUnpacker {
    /// One step of a decoding table. `base` and `extra` say which number the
    /// symbol stands for, `bits` and `next` lead to the next step.
    struct Step { var base: UInt32, next: UInt16, extra: UInt8, bits: UInt8 }
    struct Table { let steps: [Step], log: Int }

    private static let blockLimit = 128 << 10
    /// Copies may write this much past their end.
    private static let slack = 32

    private let limit: Int
    private var output: UnsafeMutablePointer<UInt8>, count = 0, room: Int
    /// The packed block, with zeros after it, so that reads need no checks.
    private let block = UnsafeMutablePointer<UInt8>.allocate(capacity: blockLimit + slack)
    private let literals = UnsafeMutablePointer<UInt8>.allocate(capacity: blockLimit + slack)
    private var frameStart = 0
    private var huffman: (steps: [UInt16], log: Int)?
    private var lengths: Table?, offsets: Table?, matches: Table?
    private var recent = (1, 4, 8)

    init(limit: Int) {
        self.limit = limit
        room = min(limit, 1 << 20) + Self.blockLimit + Self.slack
        output = UnsafeMutableRawPointer(malloc(room)!).assumingMemoryBound(to: UInt8.self)
    }

    deinit {
        free(output)
        block.deallocate()
        literals.deallocate()
    }

    func finish() -> Data {
        let data = Data(bytesNoCopy: output, count: count, deallocator: .free)
        output = UnsafeMutableRawPointer(malloc(1)!).assumingMemoryBound(to: UInt8.self)
        (count, room) = (0, 1)
        return data
    }

    // MARK: - Frames and blocks

    /// Unpacks the frame whose header starts at `place` and returns its end.
    func frame(_ bytes: Bytes, _ start: Int) throws -> Int {
        let flags = try bytes.u8(start), isSingle = flags & 0x20 != 0
        var place = start + (isSingle ? 1 : 2)
        let dictionary = [0, 1, 2, 4][flags & 3]
        for index in 0..<dictionary where try bytes.u8(place + index) != 0 { throw ReadError.unsupported("Zstandard dictionary") }
        place += dictionary + [isSingle ? 1 : 0, 2, 4, 8][flags >> 6]
        frameStart = count
        (huffman, lengths, offsets, matches) = (nil, nil, nil, nil)
        recent = (1, 4, 8)

        var isLast = false
        while !isLast {
            let header = try bytes.le16(place) | bytes.u8(place + 2) << 16, size = header >> 3
            isLast = header & 1 != 0
            place += 3
            guard size <= Self.blockLimit else { throw ReadError.damaged("Zstandard block") }
            try makeRoom()
            switch header >> 1 & 3 {
            case 0:
                try bytes.slice(place, size).buffer.copyBytes(to: UnsafeMutableRawBufferPointer(start: output + count, count: size))
                count += size
                place += size
            case 1:
                (output + count).update(repeating: UInt8(try bytes.u8(place)), count: size)
                count += size
                place += 1
            case 2:
                try bytes.slice(place, size).buffer.copyBytes(to: UnsafeMutableRawBufferPointer(start: block, count: size))
                (block + size).update(repeating: 0, count: Self.slack)
                try unpackBlock(size)
                place += size
            default: throw ReadError.damaged("Zstandard block")
            }
            guard count <= limit else { throw ReadError.tooLarge }
        }
        guard flags & 4 != 0 else { return place }
        guard try bytes.le32(place) == Int(Self.checksum(output + frameStart, count - frameStart) & 0xffff_ffff) else { throw ReadError.damaged("Zstandard checksum") }
        return place + 4
    }

    private func makeRoom() throws {
        guard room - count < Self.blockLimit + Self.slack else { return }
        room = min(limit, room * 2) + Self.blockLimit + Self.slack
        guard let larger = realloc(output, room) else { throw ReadError.tooLarge }
        output = larger.assumingMemoryBound(to: UInt8.self)
    }

    private func unpackBlock(_ size: Int) throws {
        var place = 0
        let literalCount = try readLiterals(&place, size)
        guard place < size else { throw ReadError.damaged("Zstandard sequences") }
        var sequences = Int(block[place])
        place += 1
        if sequences == 255 {
            sequences = 0x7f00 + Int(block[place]) + Int(block[place + 1]) << 8
            place += 2
        } else if sequences >= 128 {
            sequences = (sequences - 128) << 8 + Int(block[place])
            place += 1
        }
        guard sequences > 0 else {
            memcpy(output + count, literals, literalCount)
            count += literalCount
            return
        }
        let modes = Int(block[place])
        place += 1
        guard modes & 3 == 0, place < size else { throw ReadError.damaged("Zstandard sequences") }
        let lengths = try table(modes >> 6, &self.lengths, Self.lengthCodes, Self.usualLengths, maxLog: 9, &place, size)
        let offsets = try table(modes >> 4 & 3, &self.offsets, Self.offsetCodes, Self.usualOffsets, maxLog: 8, &place, size)
        let matches = try table(modes >> 2 & 3, &self.matches, Self.matchCodes, Self.usualMatches, maxLog: 9, &place, size)
        var bits = try BackwardBits(block + place, size - place)
        try lengths.steps.withUnsafeBufferPointer { a in
            try offsets.steps.withUnsafeBufferPointer { b in
                try matches.steps.withUnsafeBufferPointer { c in
                    var states = (bits.read(lengths.log), bits.read(offsets.log), bits.read(matches.log))
                    try run(sequences, (a, b, c), &states, &bits, literalCount)
                }
            }
        }
    }

    /// Each sequence copies some literals, then repeats something from before.
    private func run(_ sequences: Int, _ steps: (UnsafeBufferPointer<Step>, UnsafeBufferPointer<Step>, UnsafeBufferPointer<Step>), _ states: inout (Int, Int, Int), _ bits: inout BackwardBits, _ literalCount: Int) throws {
        var target = output + count, literal = UnsafePointer(literals), (first, second, third) = recent
        let targetEnd = target + Self.blockLimit, literalEnd = UnsafePointer(literals + literalCount), start = output + frameStart
        for index in 0..<sequences {
            let a = steps.0[states.0], b = steps.1[states.1], c = steps.2[states.2]
            // The longest offset and match need 47 bits, the rest 42.
            var word = bits.word
            let distance = Int(b.base) + BackwardBits.take(&word, b.extra)
            let match = Int(c.base) + BackwardBits.take(&word, c.extra)
            bits.left -= Int(b.extra) + Int(c.extra)
            word = bits.word
            let length = Int(a.base) + BackwardBits.take(&word, a.extra)
            bits.left -= Int(a.extra)
            if index + 1 < sequences {
                states.0 = Int(a.next) + BackwardBits.take(&word, a.bits)
                states.2 = Int(c.next) + BackwardBits.take(&word, c.bits)
                states.1 = Int(b.next) + BackwardBits.take(&word, b.bits)
                bits.left -= Int(a.bits) + Int(b.bits) + Int(c.bits)
            }

            // One to three mean an offset used before.
            let choice = distance > 3 ? 5 : length == 0 ? distance + 1 : distance
            let offset = switch choice {
            case 1: first
            case 2: second
            case 3: third
            case 4: first - 1
            default: distance - 3
            }
            if choice > 2 { third = second }
            if choice > 1 { second = first }
            first = offset

            guard bits.left >= 0, length <= literalEnd - literal, length + match <= targetEnd - target, offset > 0, offset <= target - start + length else { throw ReadError.damaged("Zstandard sequence") }
            Self.copy(target, literal, length)
            target += length
            literal += length
            Self.repeating(target, offset, match)
            target += match
        }
        let rest = literalEnd - literal
        guard bits.left == 0, rest <= targetEnd - target else { throw ReadError.damaged("Zstandard sequences") }
        memcpy(target, literal, rest)
        count = target + rest - output
        recent = (first, second, third)
    }

    /// Sixteen bytes at a time, so it may write a little too far.
    @inline(__always) private static func copy(_ target: UnsafeMutablePointer<UInt8>, _ source: UnsafePointer<UInt8>, _ length: Int) {
        let to = UnsafeMutableRawPointer(target), from = UnsafeRawPointer(source)
        var i = 0
        repeat {
            to.storeBytes(of: from.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self), toByteOffset: i, as: SIMD16<UInt8>.self)
            i += 16
        } while i < length
    }

    @inline(__always) private static func repeating(_ target: UnsafeMutablePointer<UInt8>, _ offset: Int, _ length: Int) {
        let source = target - offset
        if offset >= 16 { return copy(target, source, length) }
        // A short pattern repeats, so the same bytes are also further back.
        let far = (15 + offset) / offset * offset
        for i in 0..<min(length, far) { target[i] = source[i] }
        if length > far { copy(target + far, target, length - far) }
    }

    // MARK: - Literals

    private func readLiterals(_ place: inout Int, _ size: Int) throws -> Int {
        guard size > 0 else { throw ReadError.damaged("Zstandard block") }
        let first = Int(block[0]), kind = first & 3, format = first >> 2 & 3
        let header = Int(UnsafeRawPointer(block).loadUnaligned(as: UInt64.self).littleEndian & 0xff_ffff_ffff)
        guard kind >= 2 else {
            // Plain, or one byte many times.
            let (length, count) = format & 1 == 0 ? (1, first >> 3) : format == 1 ? (2, header >> 4 & 0xfff) : (3, header >> 4 & 0xf_ffff)
            place = length + (kind == 0 ? count : 1)
            guard count <= Self.blockLimit, place <= size else { throw ReadError.damaged("Zstandard literals") }
            if kind == 0 { memcpy(literals, block + length, count) } else { literals.update(repeating: block[length], count: count) }
            return count
        }
        let (length, width) = [(3, 10), (3, 10), (4, 14), (5, 18)][format]
        let count = header >> 4 & (1 << width - 1), packed = header >> (4 + width) & (1 << width - 1)
        place = length
        let end = length + packed
        guard count <= Self.blockLimit, end <= size else { throw ReadError.damaged("Zstandard literals") }
        if kind == 2 { huffman = try readHuffman(&place, end) }
        guard let huffman else { throw ReadError.damaged("Zstandard literals") }
        if format == 0 {
            try unpackHuffman(huffman, place, end, 0, count)
        } else {
            guard place + 6 <= end else { throw ReadError.damaged("Zstandard literals") }
            let part = (count + 3) / 4
            var start = place + 6
            for stream in 0..<4 {
                let stop = stream == 3 ? end : start + Int(block[place + stream * 2]) + Int(block[place + stream * 2 + 1]) << 8
                guard stop <= end, part * 3 <= count else { throw ReadError.damaged("Zstandard literals") }
                try unpackHuffman(huffman, start, stop, part * stream, stream == 3 ? count : part * (stream + 1))
                start = stop
            }
        }
        place = end
        return count
    }

    private func unpackHuffman(_ table: (steps: [UInt16], log: Int), _ start: Int, _ end: Int, _ from: Int, _ to: Int) throws {
        guard start < end else { throw ReadError.damaged("Zstandard literals") }
        var bits = try BackwardBits(block + start, end - start), i = from
        let shift = UInt64(64 - table.log)
        table.steps.withUnsafeBufferPointer { steps in
            while i < to {
                var word = bits.word
                // Five codes of at most 11 bits always fit in one word.
                for _ in 0..<min(5, to - i) {
                    let step = steps[Int(truncatingIfNeeded: word >> shift)]
                    literals[i] = UInt8(truncatingIfNeeded: step)
                    word <<= UInt64(step >> 8)
                    bits.left -= Int(step >> 8)
                    i += 1
                }
            }
        }
        guard bits.left == 0 else { throw ReadError.damaged("Zstandard literals") }
    }

    /// The code lengths of all bytes, themselves packed or as half bytes.
    private func readHuffman(_ place: inout Int, _ end: Int) throws -> ([UInt16], Int) {
        guard place < end else { throw ReadError.damaged("Zstandard codes") }
        let header = Int(block[place])
        var weights: [Int] = []
        place += 1
        if header >= 128 {
            let count = header - 127
            guard place + (count + 1) / 2 <= end else { throw ReadError.damaged("Zstandard codes") }
            for i in 0..<count { weights.append(Int(block[place + i / 2]) >> (i % 2 == 0 ? 4 : 0) & 15) }
            place += (count + 1) / 2
        } else {
            let stop = place + header
            guard stop <= end else { throw ReadError.damaged("Zstandard codes") }
            let table = try readTable((0..<256).map { ($0, 0) }, maxLog: 6, &place, stop)
            var bits = try BackwardBits(block + place, stop - place)
            var states = [bits.read(table.log), bits.read(table.log)], turn = 0
            while weights.count < 255 {
                let step = table.steps[states[turn]]
                weights.append(Int(step.base))
                states[turn] = Int(step.next) + bits.read(Int(step.bits))
                turn = 1 - turn
                if bits.left < 0 { weights.append(Int(table.steps[states[turn]].base)); break }
            }
            place = stop
        }
        // The last one is what is missing to a power of two.
        guard weights.count < 256, weights.allSatisfy({ $0 <= 12 }) else { throw ReadError.damaged("Zstandard codes") }
        let sum = weights.reduce(0) { $0 + (1 << $1) >> 1 }
        guard sum > 0 else { throw ReadError.damaged("Zstandard codes") }
        let log = Int.bitWidth - sum.leadingZeroBitCount, rest = 1 << log - sum
        guard log <= 11, rest & (rest - 1) == 0 else { throw ReadError.damaged("Zstandard codes") }
        weights.append(rest.trailingZeroBitCount + 1)
        var steps: [UInt16] = []
        steps.reserveCapacity(1 << log)
        for weight in 1...log {
            for (symbol, own) in weights.enumerated() where own == weight { steps += repeatElement(UInt16(log + 1 - weight) << 8 | UInt16(symbol), count: 1 << (weight - 1)) }
        }
        guard steps.count == 1 << log else { throw ReadError.damaged("Zstandard codes") }
        return (steps, log)
    }

    // MARK: - Tables

    private func table(_ mode: Int, _ kept: inout Table?, _ codes: [(Int, Int)], _ usual: Table, maxLog: Int, _ place: inout Int, _ end: Int) throws -> Table {
        switch mode {
        case 0: kept = usual
        case 1:
            guard place < end, Int(block[place]) < codes.count else { throw ReadError.damaged("Zstandard table") }
            let code = codes[Int(block[place])]
            kept = Table(steps: [Step(base: UInt32(code.0), next: 0, extra: UInt8(code.1), bits: 0)], log: 0)
            place += 1
        case 2: kept = try readTable(codes, maxLog: maxLog, &place, end)
        default: break
        }
        guard let kept else { throw ReadError.damaged("Zstandard table") }
        return kept
    }

    /// How likely each symbol is, written with as few bits as possible.
    private func readTable(_ codes: [(Int, Int)], maxLog: Int, _ place: inout Int, _ end: Int) throws -> Table {
        var position = place * 8
        func read(_ bits: Int) throws -> Int {
            guard position + bits <= end * 8 else { throw ReadError.damaged("Zstandard table") }
            let word = UnsafeRawPointer(block + position / 8).loadUnaligned(as: UInt32.self).littleEndian
            position += bits
            return Int(word) >> ((position - bits) % 8) & (1 << bits - 1)
        }
        let log = try read(4) + 5
        guard log <= maxLog else { throw ReadError.damaged("Zstandard table") }
        var left = 1 << log, chances: [Int] = []
        while left > 0 {
            let bits = Int.bitWidth - (left + 1).leadingZeroBitCount, low = 1 << (bits - 1) - 1, spare = 1 << bits - 2 - left
            // Small values take one bit less.
            var value = try read(bits - 1)
            if value >= spare {
                value |= try read(1) << (bits - 1)
                if value > low { value -= spare }
            }
            chances.append(value - 1)
            left -= abs(value - 1)
            if value == 1 {
                var more = 3
                while more == 3 {
                    more = try read(2)
                    chances += repeatElement(0, count: more)
                }
            }
            guard chances.count <= codes.count else { throw ReadError.damaged("Zstandard table") }
        }
        guard left == 0 else { throw ReadError.damaged("Zstandard table") }
        place = (position + 7) / 8
        return try Self.table(chances, log, codes)
    }

    private static func table(_ chances: [Int], _ log: Int, _ codes: [(Int, Int)]) throws -> Table {
        let size = 1 << log, step = size >> 1 + size >> 3 + 3
        var symbols = [Int](repeating: 0, count: size), seen = chances.map { abs($0) }, high = size, position = 0
        for (symbol, chance) in chances.enumerated() where chance < 0 {
            high -= 1
            symbols[high] = symbol
        }
        for (symbol, chance) in chances.enumerated() where chance > 0 {
            for _ in 0..<chance {
                symbols[position] = symbol
                repeat { position = (position + step) & (size - 1) } while position >= high
            }
        }
        guard position == 0 else { throw ReadError.damaged("Zstandard table") }
        return Table(steps: symbols.map { symbol in
            let next = seen[symbol]
            seen[symbol] += 1
            let bits = log + 1 - (Int.bitWidth - next.leadingZeroBitCount)
            return Step(base: UInt32(codes[symbol].0), next: UInt16(next << bits - size), extra: UInt8(codes[symbol].1), bits: UInt8(bits))
        }, log: log)
    }

    /// Smallest number and extra bits of each code.
    private static func codes(_ start: Int, _ plain: Int, _ extra: [Int]) -> [(Int, Int)] {
        var next = start + plain
        return (0..<plain).map { ($0 + start, 0) } + extra.map { bits in defer { next += 1 << bits }; return (next, bits) }
    }
    private static let lengthCodes = codes(0, 16, [1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
    private static let matchCodes = codes(3, 32, [1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16])
    private static let offsetCodes = (0..<32).map { (1 << $0, $0) }

    private static let usualLengths = try! table([4, 3] + [Int](repeating: 2, count: 11) + [1, 1, 1] + [Int](repeating: 2, count: 9) + [3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1], 6, lengthCodes)
    private static let usualMatches = try! table([1, 4, 3, 2, 2, 2, 2, 2, 2] + [Int](repeating: 1, count: 37) + [Int](repeating: -1, count: 7), 6, matchCodes)
    private static let usualOffsets = try! table([Int](repeating: 1, count: 6) + [2, 2, 2] + [Int](repeating: 1, count: 15) + [Int](repeating: -1, count: 5), 5, offsetCodes)

    // MARK: - Checksum

    /// XXH64 without a seed.
    private static func checksum(_ start: UnsafePointer<UInt8>, _ count: Int) -> UInt64 {
        let p1: UInt64 = 0x9e37_79b1_85eb_ca87, p2: UInt64 = 0xc2b2_ae3d_27d4_eb4f, p3: UInt64 = 0x1656_67b1_9e37_79f9, p4: UInt64 = 0x85eb_ca77_c2b2_ae63, p5: UInt64 = 0x27d4_eb2f_1656_67c5
        let raw = UnsafeRawPointer(start)
        func rotate(_ value: UInt64, _ by: UInt64) -> UInt64 { value << by | value >> (64 - by) }
        func word(_ offset: Int) -> UInt64 { raw.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian }
        func round(_ sum: UInt64, _ value: UInt64) -> UInt64 { rotate(sum &+ value &* p2, 31) &* p1 }
        var i = 0, hash = p5
        if count >= 32 {
            var (a, b, c, d) = (p1 &+ p2, p2, UInt64(0), 0 &- p1)
            while i + 32 <= count {
                (a, b, c, d) = (round(a, word(i)), round(b, word(i + 8)), round(c, word(i + 16)), round(d, word(i + 24)))
                i += 32
            }
            hash = rotate(a, 1) &+ rotate(b, 7) &+ rotate(c, 12) &+ rotate(d, 18)
            for part in [a, b, c, d] { hash = (hash ^ round(0, part)) &* p1 &+ p4 }
        }
        hash = hash &+ UInt64(count)
        while i + 8 <= count { hash = rotate(hash ^ round(0, word(i)), 27) &* p1 &+ p4; i += 8 }
        if i + 4 <= count { hash = rotate(hash ^ UInt64(raw.loadUnaligned(fromByteOffset: i, as: UInt32.self).littleEndian) &* p1, 23) &* p2 &+ p3; i += 4 }
        while i < count { hash = rotate(hash ^ UInt64(start[i]) &* p5, 11) &* p1; i += 1 }
        hash = (hash ^ hash >> 33) &* p2
        hash = (hash ^ hash >> 29) &* p3
        return hash ^ hash >> 32
    }
}

/// Bits read from the end of a block towards its start. The highest one that
/// is set marks where they begin.
private struct BackwardBits {
    private let start: UnsafeRawPointer
    /// Below zero after reading too far, which gives zeros.
    var left: Int

    /// The bytes need eight more behind them that may be read.
    init(_ start: UnsafePointer<UInt8>, _ count: Int) throws {
        guard count > 0, start[count - 1] != 0 else { throw ReadError.damaged("Zstandard bits") }
        self.start = UnsafeRawPointer(start)
        left = count * 8 - start[count - 1].leadingZeroBitCount - 1
    }

    /// The next bits, 56 at least, from the top down.
    @inline(__always) var word: UInt64 {
        if left >= 64 { return start.loadUnaligned(fromByteOffset: left >> 3 - 7, as: UInt64.self).littleEndian << UInt64(8 - left & 7) }
        return left > 0 ? start.loadUnaligned(as: UInt64.self).littleEndian << UInt64(64 - left) : 0
    }

    @inline(__always) static func take(_ word: inout UInt64, _ bits: UInt8) -> Int {
        // In two steps, because nothing at all is a shift by 64.
        let value = Int(truncatingIfNeeded: (word >> 1) >> UInt64(63 - bits))
        word <<= UInt64(bits)
        return value
    }

    mutating func read(_ bits: Int) -> Int {
        var word = word
        left -= bits
        return Self.take(&word, UInt8(bits))
    }
}
