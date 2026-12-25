import Compression
import Foundation

/// Packs data with deflate as it arrives, so a large file never has to be in
/// memory as a whole.
final class Deflate {
    private var stream: compression_stream
    private let room = 1 << 18
    private let block: UnsafeMutablePointer<UInt8>

    init() throws {
        block = .allocate(capacity: room)
        stream = compression_stream(dst_ptr: block, dst_size: 0, src_ptr: UnsafePointer(block), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw ReadError.damaged("deflate") }
    }

    deinit {
        compression_stream_destroy(&stream)
        block.deallocate()
    }

    func add(_ data: Data, isLast: Bool, _ write: (Data) throws -> Void) throws {
        try data.withUnsafeBytes { raw in
            stream.src_ptr = raw.bindMemory(to: UInt8.self).baseAddress ?? UnsafePointer(block)
            stream.src_size = raw.count
            while true {
                stream.dst_ptr = block
                stream.dst_size = room
                let status = compression_stream_process(&stream, isLast ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                let made = room - stream.dst_size
                if made > 0 { try write(Data(bytes: block, count: made)) }
                switch status {
                case COMPRESSION_STATUS_END: return
                case COMPRESSION_STATUS_OK: if !isLast, stream.src_size == 0, made < room { return }
                default: throw ReadError.damaged("deflate")
                }
            }
        }
    }
}
