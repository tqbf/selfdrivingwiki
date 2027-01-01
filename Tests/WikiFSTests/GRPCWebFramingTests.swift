#if os(macOS)
import Foundation
import Testing
@testable import WikiDaemonGRPC

/// The gRPC-Web framing codec's tests (plans/application-server-grpc-web.md
/// Step 2 item 6): every framing rule is pinned to a HAND-WRITTEN known wire
/// vector, so an encoder and decoder defect cannot hide behind a matching
/// round-trip. Split and padded chunk delivery, base64 padding edges, the
/// per-frame bound, and the trailers-only header shape are all covered here.
@Suite("GRPC-Web framing codec", .serialized, .timeLimit(.minutes(4)))
struct GRPCWebFramingTests {

    // MARK: - Hand-written wire vectors

    /// The known wire vector for one data frame carrying "abc":
    /// flag 0x00, big-endian length 3, 'a' 'b' 'c'.
    private static let abcDataFrame: [UInt8] = [
        0x00, 0x00, 0x00, 0x00, 0x03, 0x61, 0x62, 0x63,
    ]

    /// The known wire vector for one trailers frame carrying
    /// "grpc-status: 0\r\n" (16 bytes): flag 0x80, big-endian length 16.
    private static let okTrailersFrame: [UInt8] = [
        0x80, 0x00, 0x00, 0x00, 0x10,
        0x67, 0x72, 0x70, 0x63, 0x2d, 0x73, 0x74, 0x61, 0x74, 0x75, 0x73, 0x3a,
        0x20, 0x30, 0x0d, 0x0a,
    ]

    /// The known base64 of ``abcDataFrame`` (computed independently of the
    /// codec under test: `base64(00 00 00 00 03 61 62 63)`).
    private static let abcDataFrameBase64 = "AAAAAANhYmM="

    /// The known base64 of ``okTrailersFrame``.
    private static let okTrailersFrameBase64 = "gAAAABBncnBjLXN0YXR1czogMA0K"

    /// The known base64 of the CONCATENATED two-frame body (29 bytes). The
    /// text framing is ONE continuous stream, so this is not the per-frame
    /// base64 concatenation — a quantum straddles the frame boundary.
    private static let twoFrameBodyBase64 = "AAAAAANhYmOAAAAAEGdycGMtc3RhdHVzOiAwDQo="

    @Test("A data frame encodes to the hand-written wire vector")
    func dataFrameEncodesKnownVector() {
        let frame = GRPCWebFrame.dataFrame(payload: [0x61, 0x62, 0x63])
        #expect(frame.encoded() == Self.abcDataFrame)
        #expect(frame.flagByte == 0x00)
    }

    @Test("A trailers frame encodes to the hand-written wire vector")
    func trailersFrameEncodesKnownVector() {
        let frame = GRPCWebFrame.trailersFrame(
            block: GRPCWebTrailers(statusCode: 0))
        #expect(frame.encoded() == Self.okTrailersFrame)
        #expect(frame.flagByte == 0x80)
    }

    @Test("The binary framing's known body vector decodes to its frames")
    func binaryBodyKnownVectorDecodes() throws {
        let body = Self.abcDataFrame + Self.okTrailersFrame
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        let frames = try decoder.decode(body)
        try decoder.finish()
        #expect(frames.count == 2)
        #expect(frames[0].kind == .data)
        #expect(frames[0].payload == [0x61, 0x62, 0x63])
        #expect(frames[1].kind == .trailers)
        let block = try GRPCWebTrailers.parse(String(decoding: frames[1].payload, as: UTF8.self))
        #expect(block.statusCode == 0)
    }

    @Test("The text framing's known body vector is the hand-written base64")
    func textFramingKnownVector() throws {
        // One continuous base64 stream over BOTH frames — no alignment
        // between frame boundaries and base64 quanta, so the encoding is
        // NOT the per-frame base64 concatenation.
        let body = Self.abcDataFrame + Self.okTrailersFrame
        #expect(Base64Codec.encodePadded(body) == Self.twoFrameBodyBase64)

        // The per-frame base64 vectors are still exact — for a body that is
        // exactly one frame.
        #expect(Base64Codec.encodePadded(Self.abcDataFrame) == Self.abcDataFrameBase64)
        #expect(Base64Codec.encodePadded(Self.okTrailersFrame) == Self.okTrailersFrameBase64)

        // And the known continuous text decodes back to the exact frames.
        var base64 = Base64Codec.IncrementalDecoder()
        let bytes = try base64.decode([UInt8](Self.twoFrameBodyBase64.utf8))
        try base64.finish()
        #expect(bytes == body)
    }

    // MARK: - Incremental delivery

    @Test("A frame delivered one byte at a time completes only at its end")
    func byteByByteDelivery() throws {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        var frames: [GRPCWebFrame] = []
        for (index, byte) in Self.abcDataFrame.enumerated() {
            frames.append(contentsOf: try decoder.decode([byte]))
            // Nothing completes before the final byte: the decoder never
            // emits a partial frame.
            if index < Self.abcDataFrame.count - 1 {
                #expect(frames.isEmpty)
            }
        }
        try decoder.finish()
        #expect(frames.count == 1)
        #expect(frames[0].payload == [0x61, 0x62, 0x63])
    }

    @Test("A length prefix split across chunks still bounds and completes")
    func splitLengthPrefix() throws {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        // Chunk 1: the flag byte plus the FIRST prefix byte.
        var frames = try decoder.decode([0x00, 0x00])
        #expect(frames.isEmpty)
        // Chunk 2: the remaining three prefix bytes (completing 00 00 00 03)
        // plus the first payload byte 'a'.
        frames = try decoder.decode([0x00, 0x00, 0x03, 0x61])
        #expect(frames.isEmpty)
        // Chunk 3: the rest of the payload.
        frames = try decoder.decode([0x62, 0x63])
        try decoder.finish()
        #expect(frames.count == 1)
        #expect(frames[0].payload == [0x61, 0x62, 0x63])
    }

    @Test("An empty-payload frame completes at its prefix, mid-chunk or not")
    func emptyPayloadFrame() throws {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        // The whole empty frame in one chunk.
        let frames = try decoder.decode([0x00, 0x00, 0x00, 0x00, 0x00])
        #expect(frames.count == 1)
        #expect(frames[0].payload.isEmpty)

        // The same frame split so the chunk ends right after the prefix:
        // the frame completes with its prefix, with no further chunk.
        var boundary = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        #expect(try boundary.decode([0x00, 0x00, 0x00, 0x00]).isEmpty)
        #expect(try boundary.decode([0x00]).count == 1)
    }

    @Test("Multi-frame bodies streamed in small chunks emit frames as they complete")
    func multiFrameSmallChunks() throws {
        let body = Self.abcDataFrame + Self.okTrailersFrame + Self.abcDataFrame
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        var frames: [GRPCWebFrame] = []
        var firstCompletedAtChunk: Int?
        // Deliver in 3-byte chunks — misaligned with the 5-byte header.
        for (chunkIndex, start) in stride(from: 0, to: body.count, by: 3).enumerated() {
            let end = min(start + 3, body.count)
            frames.append(contentsOf: try decoder.decode(Array(body[start ..< end])))
            if firstCompletedAtChunk == nil, !frames.isEmpty {
                firstCompletedAtChunk = chunkIndex
            }
        }
        try decoder.finish()
        #expect(frames.count == 3)
        #expect(frames[0].kind == .data)
        #expect(frames[1].kind == .trailers)
        #expect(frames[2].kind == .data)
        // The first frame completed LONG before the last chunk arrived:
        // the decoder never waits for the whole body.
        #expect(firstCompletedAtChunk == 2)
    }

    @Test("A truncated stream is a decode error, not a silent partial frame")
    func truncatedStream() throws {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        #expect(try decoder.decode([0x00, 0x00, 0x00]).isEmpty)
        #expect(throws: GRPCWebFramingError.truncatedFrame) { try decoder.finish() }

        var flagOnly = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        #expect(try flagOnly.decode([0x80]).isEmpty)
        #expect(throws: GRPCWebFramingError.truncatedFrame) { try flagOnly.finish() }
    }

    @Test("An unknown flag byte is rejected")
    func invalidFlagByte() {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 1024)
        #expect(throws: GRPCWebFramingError.invalidFlagByte(0x01)) {
            _ = try decoder.decode([0x01, 0x00, 0x00, 0x00, 0x00])
        }
    }

    // MARK: - The per-frame bound

    @Test("A frame's declared length is bounded from the prefix alone")
    func frameBoundCheckedBeforeAllocation() {
        var decoder = GRPCWebFrameDecoder(maxFramePayloadBytes: 8)
        // The prefix declares 0xFFFFFFFF; no payload byte has arrived yet.
        let huge: [UInt8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF]
        #expect(throws: GRPCWebFramingError.frameTooLarge(declared: 0xFFFF_FFFF, limit: 8)) {
            _ = try decoder.decode(huge)
        }
    }

    @Test("A frame at exactly the bound is accepted; one byte more is not")
    func frameBoundEdges() throws {
        // Payload of exactly 8 bytes at a bound of 8.
        var atBound = GRPCWebFrameDecoder(maxFramePayloadBytes: 8)
        let exact: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x08] + [UInt8](repeating: 0x2A, count: 8)
        let frames = try atBound.decode(exact)
        try atBound.finish()
        #expect(frames.count == 1)
        #expect(frames[0].payload.count == 8)

        var overBound = GRPCWebFrameDecoder(maxFramePayloadBytes: 8)
        let over: [UInt8] = [0x00, 0x00, 0x00, 0x00, 0x09]
        #expect(throws: GRPCWebFramingError.frameTooLarge(declared: 9, limit: 8)) {
            _ = try overBound.decode(over)
        }
    }

    // MARK: - Base64 padding edges

    @Test("Base64 one-byte, two-byte, and three-byte tails pad correctly")
    func base64PaddingEdges() throws {
        #expect(Base64Codec.encodePadded([0x61]) == "YQ==")
        #expect(Base64Codec.encodePadded([0x61, 0x62]) == "YWI=")
        #expect(Base64Codec.encodePadded([0x61, 0x62, 0x63]) == "YWJj")
        #expect(try Base64Codec.decodePadded("YQ==") == [0x61])
        #expect(try Base64Codec.decodePadded("YWI=") == [0x61, 0x62])
        #expect(try Base64Codec.decodePadded("YWJj") == [0x61, 0x62, 0x63])
    }

    @Test("Base64 padding split across chunks still closes the quantum")
    func base64PaddingSplitAcrossChunks() throws {
        // The common split: the final padded quantum arrives in pieces.
        var decoder = Base64Codec.IncrementalDecoder()
        var bytes = try decoder.decode([UInt8]("YQ".utf8))
        #expect(bytes.isEmpty)
        bytes = try decoder.decode([UInt8]("==".utf8))
        try decoder.finish()
        #expect(bytes == [0x61])

        // The other split: one '=' in each chunk.
        var split = Base64Codec.IncrementalDecoder()
        var second = try split.decode([UInt8]("YQ=".utf8))
        #expect(second.isEmpty)
        second = try split.decode([UInt8]("=".utf8))
        try split.finish()
        #expect(second == [0x61])
    }

    @Test("Base64 rejects malformed padding and stray characters")
    func base64MalformedInputs() throws {
        // Padding in the wrong position.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            var d = Base64Codec.IncrementalDecoder()
            _ = try d.decode([UInt8]("=YQ=".utf8))
        }
        // An unpadded final quantum.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            var d = Base64Codec.IncrementalDecoder()
            _ = try d.decode([UInt8]("YWI".utf8))
            try d.finish()
        }
        // A single padding character where two are required.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            var d = Base64Codec.IncrementalDecoder()
            _ = try d.decode([UInt8]("YQ=".utf8))
            try d.finish()
        }
        // A stray character outside the alphabet.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            var d = Base64Codec.IncrementalDecoder()
            _ = try d.decode([UInt8]("YQ!=".utf8))
        }
        // Content after the padded final quantum.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            var d = Base64Codec.IncrementalDecoder()
            _ = try d.decode([UInt8]("YQ==YQ==".utf8))
        }
    }

    @Test("Base64 whitespace inside the stream is skipped, chunk boundaries included")
    func base64WhitespaceTolerance() throws {
        var decoder = Base64Codec.IncrementalDecoder()
        var bytes = try decoder.decode([UInt8]("YQ==\r\n".utf8))
        try decoder.finish()
        #expect(bytes == [0x61])

        // Whitespace splitting the quantum itself.
        var split = Base64Codec.IncrementalDecoder()
        bytes = try split.decode([UInt8]("YQ\r".utf8))
        bytes += try split.decode([UInt8]("\n==".utf8))
        try split.finish()
        #expect(bytes == [0x61])
    }

    @Test("The incremental base64 encoder emits only complete groups, then pads")
    func incrementalEncoderGroupAlignment() throws {
        var encoder = Base64Codec.IncrementalEncoder()
        var text: [UInt8] = []
        // Feed the 8-byte frame in 3-byte chunks: nothing before a full
        // 4-char group exists.
        for start in stride(from: 0, to: Self.abcDataFrame.count, by: 3) {
            let end = min(start + 3, Self.abcDataFrame.count)
            let produced = encoder.encode(Array(Self.abcDataFrame[start ..< end]))
            if end < Self.abcDataFrame.count {
                #expect(produced.count % 4 == 0)
            }
            text.append(contentsOf: produced)
        }
        text.append(contentsOf: encoder.finish())
        #expect(String(decoding: text, as: UTF8.self) == Self.abcDataFrameBase64)

        // The continuous-stream property: encoding two frames through ONE
        // encoder equals the known continuous vector, not a per-frame
        // concatenation.
        var continuous = Base64Codec.IncrementalEncoder()
        var both: [UInt8] = continuous.encode(Self.abcDataFrame)
        both.append(contentsOf: continuous.encode(Self.okTrailersFrame))
        both.append(contentsOf: continuous.finish())
        #expect(String(decoding: both, as: UTF8.self) == Self.twoFrameBodyBase64)
    }

    // MARK: - Trailers blocks

    @Test("A trailers block parses field by field from the known vector")
    func trailersBlockKnownVector() throws {
        let block = try GRPCWebTrailers.parse(
            "grpc-status: 5\r\ngrpc-message: a%20b\r\ngrpc-status-details-bin: CAE=\r\n")
        #expect(block.statusCode == 5)
        #expect(block.message == "a b")
        #expect(block.statusDetails == [0x08, 0x01])
    }

    @Test("grpc-message is percent-decoded; a plus stays a plus")
    func percentEncodingEdges() throws {
        let block = try GRPCWebTrailers.parse("grpc-status: 9\r\ngrpc-message: a+b%2Fc\r\n")
        #expect(block.message == "a+b/c")
        #expect(GRPCWebTrailers.percentEncode("a b/c+") == "a%20b%2Fc%2B")

        #expect(throws: GRPCWebFramingError.malformedPercentEncoding(raw: "%zz")) {
            _ = try GRPCWebTrailers.parse("grpc-message: %zz\r\n")
        }
        #expect(throws: GRPCWebFramingError.malformedPercentEncoding(raw: "%A")) {
            _ = try GRPCWebTrailers.parse("grpc-message: %A\r\n")
        }
        // Decoded bytes must be UTF-8.
        #expect(throws: GRPCWebFramingError.malformedPercentEncoding(raw: "%FF")) {
            _ = try GRPCWebTrailers.parse("grpc-message: %FF\r\n")
        }
    }

    @Test("Malformed trailers blocks are rejected field by field")
    func malformedTrailers() {
        // Not a key: value line.
        #expect(throws: GRPCWebFramingError.malformedTrailersBlock) {
            _ = try GRPCWebTrailers.parse("grpc-status\r\n")
        }
        // A non-integer status.
        #expect(throws: GRPCWebFramingError.malformedGRPCStatus(raw: "zero")) {
            _ = try GRPCWebTrailers.parse("grpc-status: zero\r\n")
        }
        // A repeated field.
        #expect(throws: GRPCWebFramingError.malformedTrailersBlock) {
            _ = try GRPCWebTrailers.parse("grpc-status: 0\r\ngrpc-status: 1\r\n")
        }
        // Malformed -bin base64.
        #expect(throws: GRPCWebFramingError.malformedBase64) {
            _ = try GRPCWebTrailers.parse("grpc-status-details-bin: CA!\r\n")
        }
    }

    @Test("Unknown trailer fields are kept verbatim and survive a round-trip")
    func trailerExtraFieldsRoundTrip() throws {
        let block = try GRPCWebTrailers.parse(
            "grpc-status: 0\r\nx-custom: keep me\r\ngrpc-message: ok\r\n")
        #expect(block.extraFields.count == 1)
        #expect(block.extraFields[0].name == "x-custom")
        #expect(block.extraFields[0].value == "keep me")

        let roundTripped = try GRPCWebTrailers.parse(
            String(decoding: block.encodedBlock(), as: UTF8.self))
        #expect(roundTripped == block)
    }

    @Test("Bare-LF line endings are tolerated in a trailers block")
    func trailersBareLF() throws {
        let block = try GRPCWebTrailers.parse("grpc-status: 3\ngrpc-message: x\n")
        #expect(block.statusCode == 3)
        #expect(block.message == "x")
    }

    // MARK: - The trailers-only response shape

    @Test("The trailers-only shape carries the fields as HTTP header pairs")
    func trailersOnlyHeaderShape() {
        let trailers = GRPCWebTrailers(
            statusCode: 5,
            message: "a b",
            statusDetails: [0x08, 0x01])
        let fields = trailers.trailersOnlyHeaderFields()
        // The hand-written shape: status, percent-encoded message, base64
        // details — the -bin value stays base64 (both framings).
        #expect(fields.count == 3)
        #expect(fields[0].name == "grpc-status")
        #expect(fields[0].value == "5")
        #expect(fields[1].name == "grpc-message")
        #expect(fields[1].value == "a%20b")
        #expect(fields[2].name == "grpc-status-details-bin")
        #expect(fields[2].value == "CAE=")
    }

    @Test("An ok trailers-only shape carries only the status")
    func trailersOnlyOKShape() {
        let fields = GRPCWebTrailers(statusCode: 0).trailersOnlyHeaderFields()
        #expect(fields == [GRPCWebTrailerField(name: "grpc-status", value: "0")])
    }

    // MARK: - Encoder

    @Test("The frame encoder writes each frame independently")
    func frameEncoderIndependence() throws {
        let encoder = GRPCWebFrameEncoder()
        let data = encoder.encode(.dataFrame(payload: [0x61, 0x62, 0x63]))
        #expect(data == Self.abcDataFrame)
        let trailers = encoder.encode(
            .trailersFrame(block: GRPCWebTrailers(statusCode: 0)))
        #expect(trailers == Self.okTrailersFrame)
    }

    @Test("Streaming replies encode data frames as they arrive, trailers last")
    func streamingEncodeShape() {
        let encoder = GRPCWebFrameEncoder()
        let first = encoder.encode(.dataFrame(payload: [0x01]))
        let second = encoder.encode(.dataFrame(payload: [0x02, 0x03]))
        let last = encoder.encode(.trailersFrame(block: GRPCWebTrailers(statusCode: 0)))
        // Each write is exactly one complete frame.
        #expect(first.count == 6)
        #expect(second.count == 7)
        #expect(last.count == Self.okTrailersFrame.count)
        #expect(first[0] == 0x00)
        #expect(second[0] == 0x00)
        #expect(last[0] == 0x80)
    }
}
#endif
