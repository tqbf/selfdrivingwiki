#if os(macOS)
import Foundation

/// The gRPC-Web framing codec (Phase 4, plans/application-server-grpc-web.md
/// Step 2): the wire shapes of the transport the contract fixes for browser
/// and phone clients — `application/grpc-web+proto` (binary) for unary calls
/// and `application/grpc-web-text` (base64) for unary calls and server
/// streaming.
///
/// A gRPC-Web body is a byte stream of frames. One frame is a single flag
/// byte (`0x00` data, `0x80` trailers), a 4-byte big-endian payload length,
/// then that many payload bytes. A data frame payload is one encoded
/// message; a trailers frame payload is a trailers block (see
/// ``GRPCWebTrailers``). In the text framing the SAME byte stream is
/// base64-encoded as ONE stream — frame boundaries carry no alignment
/// requirement, so the base64 translation is a continuous, incremental pass
/// in both directions and a body is never buffered to translate one frame.
///
/// Everything here is I/O-free: byte arrays in, byte arrays and values out.
/// The listener (``GRPCWebListener``) feeds body chunks in as they arrive and
/// pulls frames out as they complete.

/// One decoded (or to-be-encoded) gRPC-Web frame.
public struct GRPCWebFrame: Sendable, Equatable {

    /// The flag byte's meaning: `0x00` carries a message, `0x80` carries the
    /// trailers block. Any other flag byte is a decode error — the contract
    /// defines exactly these two.
    public enum Kind: Sendable, Equatable {
        case data
        case trailers
    }

    /// The contract's two flag bytes.
    public static let dataFlag: UInt8 = 0x00
    public static let trailersFlag: UInt8 = 0x80

    public let kind: Kind
    public let payload: [UInt8]

    public init(kind: Kind, payload: [UInt8]) {
        self.kind = kind
        self.payload = payload
    }

    /// The flag byte for this frame's kind.
    public var flagByte: UInt8 {
        switch kind {
        case .data: return Self.dataFlag
        case .trailers: return Self.trailersFlag
        }
    }

    /// The complete wire form of this frame: flag byte, 4-byte big-endian
    /// length, payload.
    public func encoded() -> [UInt8] {
        var bytes: [UInt8] = [flagByte]
        let length = UInt32(payload.count)
        bytes.append(UInt8(truncatingIfNeeded: length >> 24))
        bytes.append(UInt8(truncatingIfNeeded: length >> 16))
        bytes.append(UInt8(truncatingIfNeeded: length >> 8))
        bytes.append(UInt8(truncatingIfNeeded: length))
        bytes.append(contentsOf: payload)
        return bytes
    }

    /// The wire form of one data frame for one encoded message.
    public static func dataFrame(payload: [UInt8]) -> GRPCWebFrame {
        GRPCWebFrame(kind: .data, payload: payload)
    }

    /// The wire form of one trailers frame for one trailers block.
    public static func trailersFrame(block: GRPCWebTrailers) -> GRPCWebFrame {
        GRPCWebFrame(kind: .trailers, payload: block.encodedBlock())
    }
}

/// Every way the codec can reject input. The listener maps these onto its
/// transport failures (they never carry a `wiki.api.v1` `ErrorDetail`).
public enum GRPCWebFramingError: Error, Equatable, Sendable {
    /// A frame's declared payload length exceeds the configured bound. Raised
    /// from the length prefix alone, BEFORE any payload allocation.
    case frameTooLarge(declared: UInt64, limit: UInt64)
    /// The byte stream ended mid-frame (not enough bytes for the flag byte,
    /// the length prefix, or the declared payload).
    case truncatedFrame
    /// A flag byte outside the contract's two defined values.
    case invalidFlagByte(UInt8)
    /// The trailers block is not `key: value` lines, or a field repeats.
    case malformedTrailersBlock
    /// `grpc-status` is present but is not an integer.
    case malformedGRPCStatus(raw: String)
    /// `grpc-message` is not valid percent-encoding (`%` must lead two hex
    /// digits, and the decoded bytes must be UTF-8).
    case malformedPercentEncoding(raw: String)
    /// The text framing's base64 stream is not valid base64: a character
    /// outside the alphabet, `=` in a non-padding position, or a final
    /// quantum without padding.
    case malformedBase64
}

/// An incremental gRPC-Web frame decoder. Body chunks arrive as they come off
/// the socket; completed frames come out as they complete. The decoder holds
/// at most the CURRENT frame's bytes — never a whole body — and checks a
/// frame's declared length against the bound BEFORE growing its buffer.
public struct GRPCWebFrameDecoder: Sendable {

    /// The largest frame payload this decoder will materialize. One data
    /// frame carries one message, so the contract's 4 MiB encoded-message
    /// bound fits exactly; the trailers block rides the same bound. A
    /// long-lived watch stream carries NO cumulative bound — this bound is
    /// PER FRAME only.
    public let maxFramePayloadBytes: UInt64

    /// The frame currently being assembled. Holds the 4-byte length prefix
    /// until it completes, then the payload bytes.
    private var pending: [UInt8] = []
    /// The declared length of the current frame (nil until the prefix
    /// arrived).
    private var declaredLength: UInt32?
    /// The current frame's flag byte (nil until seen).
    private var pendingFlag: UInt8?
    /// Set when a decode error occurred; the decoder refuses further input.
    private var failed: GRPCWebFramingError?

    public init(maxFramePayloadBytes: UInt64) {
        self.maxFramePayloadBytes = maxFramePayloadBytes
    }

    /// Whether a decode error has occurred. The listener drains any
    /// completed frames and then fails the call.
    public var failure: GRPCWebFramingError? { failed }

    /// Feed one body chunk; the frames it completed come back in order.
    /// Empty chunks are legal (a keep-alive read) and yield nothing.
    public mutating func decode(_ chunk: [UInt8]) throws -> [GRPCWebFrame] {
        if let failed { throw failed }
        var frames: [GRPCWebFrame] = []
        var index = 0
        while index < chunk.count {
            if declaredLength == nil {
                // Header phase: one flag byte, then a 4-byte big-endian
                // length prefix.
                if pendingFlag == nil {
                    let flag = chunk[index]
                    index += 1
                    guard flag == GRPCWebFrame.dataFlag || flag == GRPCWebFrame.trailersFlag else {
                        let error = GRPCWebFramingError.invalidFlagByte(flag)
                        failed = error
                        throw error
                    }
                    pendingFlag = flag
                    continue
                }
                let needed = 4 - pending.count
                let available = min(needed, chunk.count - index)
                pending.append(contentsOf: chunk[index ..< index + available])
                index += available
                if pending.count == 4 {
                    let declared = (UInt64(pending[0]) << 24)
                        | (UInt64(pending[1]) << 16)
                        | (UInt64(pending[2]) << 8)
                        | UInt64(pending[3])
                    // Bound BEFORE allocation: the prefix alone decides.
                    if declared > maxFramePayloadBytes {
                        let error = GRPCWebFramingError.frameTooLarge(
                            declared: declared, limit: maxFramePayloadBytes)
                        failed = error
                        throw error
                    }
                    pending.removeAll(keepingCapacity: false)
                    declaredLength = UInt32(declared)
                    if declared == 0 {
                        // An empty-payload frame completes with its prefix;
                        // emit it even when this chunk carried nothing more.
                        // The flag is set — the header phase guarantees it.
                        guard let flag = pendingFlag else {
                            throw GRPCWebFramingError.truncatedFrame
                        }
                        frames.append(Self.completedFrame(flag: flag, payload: []))
                        pendingFlag = nil
                        declaredLength = nil
                    }
                }
                continue
            }
            // Payload phase: accumulate exactly the declared length.
            guard let declared = declaredLength, let flag = pendingFlag else {
                // Unreachable: this phase only runs with a completed header.
                throw GRPCWebFramingError.truncatedFrame
            }
            let remaining = Int(declared) - pending.count
            let available = min(remaining, chunk.count - index)
            pending.append(contentsOf: chunk[index ..< index + available])
            index += available
            if pending.count == Int(declared) {
                frames.append(Self.completedFrame(flag: flag, payload: pending))
                pending = []
                pendingFlag = nil
                declaredLength = nil
            }
        }
        return frames
    }

    /// The stream ended: any partially assembled frame is a truncation.
    public mutating func finish() throws {
        if let failed { throw failed }
        if declaredLength != nil || pendingFlag != nil {
            throw GRPCWebFramingError.truncatedFrame
        }
    }

    private static func completedFrame(
        flag: UInt8, payload: [UInt8]
    ) -> GRPCWebFrame {
        let kind: GRPCWebFrame.Kind = flag == GRPCWebFrame.trailersFlag ? .trailers : .data
        return GRPCWebFrame(kind: kind, payload: payload)
    }
}

/// An incremental gRPC-Web frame ENCODER for a response body. The listener
/// writes frames as the upstream delivers them; each frame's wire bytes are
/// produced independently — no cross-frame buffering — so a long-lived watch
/// stream never accumulates.
public struct GRPCWebFrameEncoder: Sendable {

    public init() {}

    /// The wire bytes of one frame. Stateless by design: the caller writes
    /// the result to the socket and retains nothing.
    public func encode(_ frame: GRPCWebFrame) -> [UInt8] {
        frame.encoded()
    }
}

/// One non-modeled trailers field, kept verbatim.
public struct GRPCWebTrailerField: Sendable, Equatable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// One parsed (or to-be-produced) gRPC-Web trailers block. Field-by-field,
/// per the contract's "Errors on the wire": `grpc-status` holds the gRPC
/// status code; `grpc-message` holds the percent-encoded message; the
/// `-bin` fields hold base64 bytes (`grpc-status-details-bin` carries the
/// packed `wiki.api.v1` status). Unknown fields are kept verbatim so a
/// forwarder can carry them.
public struct GRPCWebTrailers: Sendable, Equatable {

    /// The gRPC status code (`grpc-status`). Absent means the block did not
    /// carry one — the caller treats that as a malformed trailers answer.
    public let statusCode: Int?
    /// The percent-DECODED message (`grpc-message`). Absent means no field.
    public let message: String?
    /// The base64-DECODED `grpc-status-details-bin` bytes.
    public let statusDetails: [UInt8]?
    /// Every other field, in order of appearance (never one the struct
    /// already models).
    public let extraFields: [GRPCWebTrailerField]

    public init(
        statusCode: Int?,
        message: String? = nil,
        statusDetails: [UInt8]? = nil,
        extraFields: [GRPCWebTrailerField] = []
    ) {
        self.statusCode = statusCode
        self.message = message
        self.statusDetails = statusDetails
        self.extraFields = extraFields
    }

    /// Parse a trailers block field by field. Lines are `key: value`,
    /// separated by CRLF (a bare LF is tolerated; the final terminator is
    /// optional).
    public static func parse(_ text: String) throws -> GRPCWebTrailers {
        var status: Int?
        var message: String?
        var details: [UInt8]?
        var extras: [GRPCWebTrailerField] = []

        var lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        // A trailing terminator produces one empty tail line; drop only that.
        if lines.last == "" { lines.removeLast() }

        for line in lines {
            // An empty line mid-block is tolerated (defensive; a conforming
            // writer never produces one).
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                throw GRPCWebFramingError.malformedTrailersBlock
            }
            let name = String(line[line.startIndex ..< colon])
            guard !name.isEmpty else { throw GRPCWebFramingError.malformedTrailersBlock }
            // One optional space after the colon: the block always writes
            // "key: value".
            var value = String(line.suffix(from: line.index(after: colon)))
            if value.hasPrefix(" ") { value.removeFirst() }
            switch name {
            case "grpc-status":
                guard status == nil else { throw GRPCWebFramingError.malformedTrailersBlock }
                guard let parsed = Int(value) else {
                    throw GRPCWebFramingError.malformedGRPCStatus(raw: value)
                }
                status = parsed
            case "grpc-message":
                guard message == nil else { throw GRPCWebFramingError.malformedTrailersBlock }
                message = try percentDecode(value)
            case "grpc-status-details-bin":
                guard details == nil else { throw GRPCWebFramingError.malformedTrailersBlock }
                details = try Base64Codec.decodePadded(value)
            default:
                extras.append(GRPCWebTrailerField(name: name, value: value))
            }
        }
        return GRPCWebTrailers(
            statusCode: status, message: message, statusDetails: details,
            extraFields: extras)
    }

    /// The block's wire text: `key: value` lines, each CRLF-terminated.
    public func encodedBlock() -> [UInt8] {
        var text = ""
        if let statusCode { text += "grpc-status: \(statusCode)\r\n" }
        if let message { text += "grpc-message: \(Self.percentEncode(message))\r\n" }
        if let statusDetails {
            text += "grpc-status-details-bin: \(Base64Codec.encodePadded(statusDetails))\r\n"
        }
        for field in extraFields {
            text += "\(field.name): \(field.value)\r\n"
        }
        return [UInt8](text.utf8)
    }

    /// The trailers-only response shape: the same fields as HTTP response
    /// header pairs, for a call that fails before any message. The `-bin`
    /// value stays base64 (the contract: base64 in both framings).
    public func trailersOnlyHeaderFields() -> [GRPCWebTrailerField] {
        var fields: [GRPCWebTrailerField] = []
        if let statusCode { fields.append(GRPCWebTrailerField(name: "grpc-status", value: String(statusCode))) }
        if let message { fields.append(GRPCWebTrailerField(name: "grpc-message", value: Self.percentEncode(message))) }
        if let statusDetails {
            fields.append(GRPCWebTrailerField(
                name: "grpc-status-details-bin", value: Base64Codec.encodePadded(statusDetails)))
        }
        for field in extraFields {
            fields.append(GRPCWebTrailerField(name: field.name, value: field.value))
        }
        return fields
    }

    /// gRPC percent-encoding: bytes outside the unreserved set are encoded
    /// as `%XX`. `+` is a literal plus — this is NOT form encoding.
    public static func percentEncode(_ message: String) -> String {
        let unreserved = Set(
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~")
        var out = ""
        for byte in message.utf8 {
            let scalar = Character(Unicode.Scalar(byte))
            if unreserved.contains(scalar) {
                out.append(scalar)
            } else {
                out += String(format: "%%%02X", byte)
            }
        }
        return out
    }

    /// gRPC percent-decoding. `%` must lead exactly two hex digits; `+`
    /// stays a plus; the decoded bytes must be UTF-8.
    public static func percentDecode(_ value: String) throws -> String {
        let bytes = Array(value.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%") {
                guard index + 2 < bytes.count else {
                    throw GRPCWebFramingError.malformedPercentEncoding(raw: value)
                }
                guard let high = hexDigit(bytes[index + 1]),
                      let low = hexDigit(bytes[index + 2])
                else {
                    throw GRPCWebFramingError.malformedPercentEncoding(raw: value)
                }
                out.append(high << 4 | low)
                index += 3
            } else {
                out.append(byte)
                index += 1
            }
        }
        guard let decoded = String(bytes: out, encoding: .utf8) else {
            throw GRPCWebFramingError.malformedPercentEncoding(raw: value)
        }
        return decoded
    }

    private static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0") ... UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a") ... UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A") ... UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}

/// The incremental base64 translation for the text framing. Both directions
/// are STREAMING: the decoder consumes arbitrary chunk boundaries (quantum
/// state carries across chunks) and the encoder emits only complete 4-char
/// groups, holding the remainder until `finish()` pads it.
///
/// Whitespace inside the stream (CR, LF, space, tab) is skipped — a proxy may
/// wrap the body. Padding is REQUIRED on the final quantum: a conforming
/// gRPC-Web body always pads, so an unpadded tail is a framing error, not a
/// guess.
public enum Base64Codec {

    /// Decode one chunk of a base64 stream; returns the bytes that completed
    /// 4-char groups. Chunk boundaries may fall anywhere, including inside a
    /// quantum.
    public struct IncrementalDecoder: Sendable {

        /// Marks `=` inside a staged quantum; real values are 0–63.
        fileprivate static let paddingSentinel: UInt8 = 0xFF

        private var quantum: [UInt8] = []
        private var seenPadding = false

        public init() {}

        /// Feed one chunk of the base64 text stream.
        public mutating func decode(_ chunk: [UInt8]) throws -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(chunk.count / 4 * 3 + 3)
            for byte in chunk {
                // Whitespace never enters a quantum.
                switch byte {
                case UInt8(ascii: "\r"), UInt8(ascii: "\n"),
                     UInt8(ascii: " "), UInt8(ascii: "\t"):
                    continue
                default: break
                }
                if byte == UInt8(ascii: "=") {
                    // '=' may only close a quantum: it arrives as the third
                    // or fourth char ("YQ==", "YWI="), and only one padded
                    // quantum ends the stream — after it, the content guard
                    // below rejects everything else.
                    guard quantum.count >= 2, quantum.count <= 3 else {
                        throw GRPCWebFramingError.malformedBase64
                    }
                    quantum.append(Self.paddingSentinel)
                    seenPadding = true
                } else {
                    guard !seenPadding, let value = Self.base64Value(byte) else {
                        throw GRPCWebFramingError.malformedBase64
                    }
                    quantum.append(value)
                }
                if quantum.count == 4 {
                    out.append(contentsOf: try Self.decodeQuantum(quantum))
                    quantum.removeAll(keepingCapacity: true)
                }
            }
            return out
        }

        /// The stream ended: the final quantum must be padded (and therefore
        /// already consumed — anything left is unpadded and malformed).
        public mutating func finish() throws {
            if quantum.isEmpty { return }
            throw GRPCWebFramingError.malformedBase64
        }

        /// Whether the decoded stream is complete (no leftover unpadded
        /// quantum). Read-only, so a caller can check without a copy-back.
        public var isComplete: Bool { quantum.isEmpty }

        private static func decodeQuantum(_ quantum: [UInt8]) throws -> [UInt8] {
            // Exactly four chars; the sentinel marks '='.
            let pad0 = quantum[0] == paddingSentinel
            let pad1 = quantum[1] == paddingSentinel
            let pad2 = quantum[2] == paddingSentinel
            let pad3 = quantum[3] == paddingSentinel
            switch (pad0, pad1, pad2, pad3) {
            case (false, false, false, false):
                return [
                    quantum[0] << 2 | quantum[1] >> 4,
                    quantum[1] << 4 | quantum[2] >> 2,
                    quantum[2] << 6 | quantum[3],
                ]
            case (false, false, true, true):
                return [quantum[0] << 2 | quantum[1] >> 4]
            case (false, false, false, true):
                return [
                    quantum[0] << 2 | quantum[1] >> 4,
                    quantum[1] << 4 | quantum[2] >> 2,
                ]
            default:
                // Leading or interior padding is malformed.
                throw GRPCWebFramingError.malformedBase64
            }
        }

        private static func base64Value(_ byte: UInt8) -> UInt8? {
            switch byte {
            case UInt8(ascii: "A") ... UInt8(ascii: "Z"): return byte - UInt8(ascii: "A")
            case UInt8(ascii: "a") ... UInt8(ascii: "z"): return byte - UInt8(ascii: "a") + 26
            case UInt8(ascii: "0") ... UInt8(ascii: "9"): return byte - UInt8(ascii: "0") + 52
            case UInt8(ascii: "+"): return 62
            case UInt8(ascii: "/"): return 63
            default: return nil
            }
        }
    }

    /// One-shot padded decode (trailer `-bin` values, test vectors).
    public static func decodePadded(_ text: String) throws -> [UInt8] {
        var decoder = IncrementalDecoder()
        let bytes = try decoder.decode([UInt8](text.utf8))
        // A leftover quantum means the input ended unpadded — an error.
        try decoder.finish()
        return bytes
    }

    /// Encode one chunk of a byte stream; returns complete 4-char groups
    /// only. Frame boundaries need no alignment — the stream is continuous.
    public struct IncrementalEncoder: Sendable {

        private var remainder: [UInt8] = []

        public init() {}

        /// Feed bytes; get back 4-char-aligned base64 text.
        public mutating func encode(_ chunk: [UInt8]) -> [UInt8] {
            var bytes = remainder
            bytes.append(contentsOf: chunk)
            remainder = []
            var out: [UInt8] = []
            out.reserveCapacity((bytes.count / 3 + 1) * 4)
            let fullGroups = bytes.count / 3
            for group in 0 ..< fullGroups {
                out.append(contentsOf: Self.encodeGroup(
                    bytes[group * 3], bytes[group * 3 + 1], bytes[group * 3 + 2],
                    padCount: 0))
            }
            if bytes.count % 3 > 0 {
                remainder = Array(bytes[fullGroups * 3 ..< bytes.count])
            }
            return out
        }

        /// The stream ended: pad and emit the remainder.
        public mutating func finish() -> [UInt8] {
            switch remainder.count {
            case 0:
                return []
            case 1:
                let out = Self.encodeGroup(remainder[0], 0, 0, padCount: 2)
                remainder = []
                return out
            case 2:
                let out = Self.encodeGroup(remainder[0], remainder[1], 0, padCount: 1)
                remainder = []
                return out
            default:
                // Unreachable: encode() always leaves a 0-2 byte remainder.
                remainder = []
                return []
            }
        }

        private static func encodeGroup(
            _ a: UInt8, _ b: UInt8, _ c: UInt8, padCount: Int
        ) -> [UInt8] {
            let alphabet = Array(
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
            var chars: [UInt8] = [
                alphabet[Int(a) >> 2],
                alphabet[Int(a & 0x03) << 4 | Int(b) >> 4],
                alphabet[Int(b & 0x0F) << 2 | Int(c) >> 6],
                alphabet[Int(c & 0x3F)],
            ]
            if padCount > 0 {
                for index in (4 - padCount) ..< 4 { chars[index] = UInt8(ascii: "=") }
            }
            return chars
        }
    }

    /// One-shot padded encode (`-bin` header values, test vectors).
    public static func encodePadded(_ bytes: [UInt8]) -> String {
        var encoder = IncrementalEncoder()
        var out = encoder.encode(bytes)
        out.append(contentsOf: encoder.finish())
        return String(decoding: out, as: UTF8.self)
    }
}
#endif
