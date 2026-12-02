import Compression
import Foundation

/// A compact envelope for rebuildable SQLite index rows. Existing uncompressed
/// JSON rows remain readable. This type is never used for remote v3 payloads.
public enum LocalIndexPayload {
    private static let magic = Data([0x43, 0x54, 0x49, 0x02])
    private static let priorMagic = Data([0x43, 0x54, 0x49, 0x01])
    private static let sizeLimit = 16 * 1024 * 1024
    /// Chunk details already have SQLite columns. This marker distinguishes
    /// them from older rows where the JSON payload is authoritative.
    public static let columnBackedChunk = Data([0x43, 0x54, 0x43, 0x01])

    public struct Encoder {
        private var scratch = Data(count: compression_encode_scratch_buffer_size(COMPRESSION_ZLIB))

        public init() {}

        public mutating func compact(_ input: Data) -> Data {
            scratch.withUnsafeMutableBytes { bytes in
                LocalIndexPayload.compact(input, scratch: bytes.baseAddress)
            }
        }
    }

    public static func compact(_ input: Data) -> Data {
        compact(input, scratch: nil)
    }

    private static func compact(_ input: Data, scratch: UnsafeMutableRawPointer?) -> Data {
        guard input.count >= 128, input.count <= sizeLimit else { return input }
        var compressed = Data(count: input.count - 8)
        let count = compressed.withUnsafeMutableBytes { output in
            input.withUnsafeBytes { source -> Int in
                guard let destination = output.bindMemory(to: UInt8.self).baseAddress,
                      let origin = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(
                    destination, output.count, origin, source.count, scratch, COMPRESSION_ZLIB
                )
            }
        }
        guard count > 0, count + 8 < input.count else { return input }
        var envelope = magic
        var size = UInt32(input.count).bigEndian
        withUnsafeBytes(of: &size) { envelope.append(contentsOf: $0) }
        envelope.append(compressed.prefix(count))
        return envelope
    }

    public static func json(_ payload: Data) throws -> Data {
        let algorithm: compression_algorithm
        if payload.starts(with: magic) {
            algorithm = COMPRESSION_ZLIB
        } else if payload.starts(with: priorMagic) {
            algorithm = COMPRESSION_LZFSE
        } else {
            return payload
        }
        guard payload.count > 8 else { throw CocoaError(.fileReadCorruptFile) }
        let size = payload.dropFirst(4).prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        guard size >= 128, size <= sizeLimit else { throw CocoaError(.fileReadCorruptFile) }
        var expanded = Data(count: size + 1)
        let count = expanded.withUnsafeMutableBytes { output in
            payload.dropFirst(8).withUnsafeBytes { source -> Int in
                guard let destination = output.bindMemory(to: UInt8.self).baseAddress,
                      let origin = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    destination, output.count, origin, source.count, nil, algorithm
                )
            }
        }
        guard count == size else { throw CocoaError(.fileReadCorruptFile) }
        expanded.removeLast()
        return expanded
    }
}
