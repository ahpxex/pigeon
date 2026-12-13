import Foundation

/// Turns `Link.Message`s into Noise plaintexts and back.
///
/// A message is encoded once, compressed when that pays (terminal output
/// is text; a 5 MB scrollback snapshot shrinks several times), then cut
/// into records that fit one Noise transport message each:
///
///     record   = flags(u8) chunk
///     flags    = bit 0: last record of the message
///                bit 1: the message is LZFSE-compressed
///     message  = 1 JSON(Control)
///              | 2 stream(u32 BE) seq(u64 BE) frame
///     frame    = 1 snapshot-bytes | 2 output-bytes
///              | 3 cols(u16) rows(u16) cellW(u32) cellH(u32)   (BE)
///              | 4                                              (closed)
public enum LinkCodec {
    public enum Failure: Error, Equatable {
        case malformed(String)
        case tooLarge
    }

    /// Room for the Noise tag in a 65535-byte message, and for our flags.
    public static let maxRecordPayload = Noise.maxMessage - Noise.tagLength - 1
    /// A reassembled message never exceeds this (a snapshot at Ghostty's
    /// largest scrollback is far smaller); more means a broken peer.
    public static let maxMessage = 256 << 20
    static let compressAbove = 512

    public static func encode(_ message: Link.Message) throws -> [Data] {
        var body = Data()
        var compressible = false
        switch message {
        case .control(let control):
            body.append(1)
            body.append(try JSONEncoder().encode(control))
        case .frame(let frame):
            body.append(2)
            body.appendBE(frame.stream)
            body.appendBE(frame.seq)
            switch frame.frame {
            case .snapshot(let data):
                body.append(1); body.append(data); compressible = true
            case .output(let data):
                body.append(2); body.append(data); compressible = true
            case .resize(let cols, let rows, let cellWidth, let cellHeight):
                body.append(3)
                body.appendBE(cols); body.appendBE(rows); body.appendBE(cellWidth); body.appendBE(cellHeight)
            case .closed:
                body.append(4)
            }
        }
        var flags: UInt8 = 0
        if compressible, body.count > compressAbove,
           let packed = try? (body as NSData).compressed(using: .lzfse) as Data,
           packed.count < body.count {
            body = packed
            flags |= 2
        }
        var records: [Data] = []
        var offset = body.startIndex
        repeat {
            let end = min(offset + maxRecordPayload, body.endIndex)
            var record = Data([flags | (end == body.endIndex ? 1 : 0)])
            record.append(body[offset..<end])
            records.append(record)
            offset = end
        } while offset < body.endIndex
        return records
    }

    /// Reassembles records into messages, in order.
    public struct Decoder {
        private var pending = Data()
        private var pendingFlags: UInt8?

        public init() {}

        /// Feed one record; returns a message when it was the last one.
        public mutating func feed(_ record: Data) throws -> Link.Message? {
            guard let flags = record.first else { throw Failure.malformed("empty record") }
            if let expected = pendingFlags, expected & 2 != flags & 2 {
                throw Failure.malformed("compression flag changed mid-message")
            }
            pendingFlags = flags
            pending.append(record.dropFirst())
            guard pending.count <= LinkCodec.maxMessage else { throw Failure.tooLarge }
            guard flags & 1 != 0 else { return nil }
            var body = pending
            pending = Data()
            pendingFlags = nil
            if flags & 2 != 0 {
                guard let unpacked = try? (body as NSData).decompressed(using: .lzfse) as Data else {
                    throw Failure.malformed("bad compression")
                }
                guard unpacked.count <= LinkCodec.maxMessage else { throw Failure.tooLarge }
                body = unpacked
            }
            return try LinkCodec.decodeBody(body)
        }
    }

    static func decodeBody(_ body: Data) throws -> Link.Message {
        var reader = Reader(body)
        switch try reader.byte() {
        case 1:
            do {
                return .control(try JSONDecoder().decode(Link.Control.self, from: reader.rest()))
            } catch {
                throw Failure.malformed("control: \(error)")
            }
        case 2:
            let stream: UInt32 = try reader.int()
            let seq: UInt64 = try reader.int()
            let frame: Link.TerminalFrame
            switch try reader.byte() {
            case 1: frame = .snapshot(reader.rest())
            case 2: frame = .output(reader.rest())
            case 3:
                frame = .resize(cols: try reader.int(), rows: try reader.int(),
                                cellWidth: try reader.int(), cellHeight: try reader.int())
            case 4: frame = .closed
            case let kind: throw Failure.malformed("frame kind \(kind)")
            }
            return .frame(Link.StreamFrame(stream: stream, seq: seq, frame: frame))
        case let kind:
            throw Failure.malformed("message kind \(kind)")
        }
    }

    struct Reader {
        let data: Data
        var offset: Int
        init(_ data: Data) { self.data = data; offset = data.startIndex }

        mutating func byte() throws -> UInt8 {
            guard offset < data.endIndex else { throw Failure.malformed("truncated") }
            defer { offset += 1 }
            return data[offset]
        }

        mutating func int<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            guard data.endIndex - offset >= size else { throw Failure.malformed("truncated") }
            var value: T = 0
            for index in 0..<size { value = value << 8 | T(data[offset + index]) }
            offset += size
            return value
        }

        mutating func rest() -> Data {
            defer { offset = data.endIndex }
            return Data(data[offset...])
        }
    }
}

extension Data {
    mutating func appendBE<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}
