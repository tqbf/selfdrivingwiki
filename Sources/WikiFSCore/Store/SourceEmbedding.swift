import Foundation

// pattern: Imperative Shell

/// Determines who runs inference after a source mutation commits.
public enum SourceEmbeddingExecutionPolicy: Sendable {
    case synchronous
    case daemonManaged
}

/// One loaded model and its callable embedding operation. Capture both for the
/// entire job so a replacement model cannot supply half of a certificate.
public struct SourceEmbeddingModel: Sendable {
    public let identifier: String
    private let embeddingBlob: @Sendable (String) -> Data?

    public init(identifier: String, embeddingBlob: @escaping @Sendable (String) -> Data?) {
        self.identifier = identifier
        self.embeddingBlob = embeddingBlob
    }

    public static func current() -> Self? {
        guard let embedder = EmbeddingService.loadedEmbedder() else { return nil }
        return Self(identifier: type(of: embedder).identifier) { text in
            EmbeddingService.embeddingBlob(for: text, using: embedder)
        }
    }

    /// A nil result means incomplete work. An empty array is a valid result
    /// only when the chunker selects no text.
    public func embedChunks(
        for text: String, shouldCancel: @Sendable () -> Bool = { false }
    ) -> [Data]? {
        let inputs = EmbeddingService.chunks(for: text)
        var chunks: [Data] = []
        chunks.reserveCapacity(inputs.count)
        for input in inputs {
            guard !shouldCancel(), let blob = embeddingBlob(input), !blob.isEmpty else { return nil }
            chunks.append(blob)
        }
        return shouldCancel() ? nil : chunks
    }
}

enum SourceEmbeddingMarkdownIdentity: Equatable, Sendable {
    case absent
    case blob(String)
    case legacy(SourceMarkdownVersionID)

    enum Kind: String {
        case absent, blob, legacy
    }

    var kind: Kind {
        switch self {
        case .absent: .absent
        case .blob: .blob
        case .legacy: .legacy
        }
    }

    var blobHash: String? {
        if case .blob(let hash) = self { return hash }
        return nil
    }
}

struct SourceEmbeddingIdentity: Equatable, Sendable {
    // Change when the text format, chunker, or chunk sampling policy changes.
    static let currentChunkRevision = 1

    let markdown: SourceEmbeddingMarkdownIdentity
    let titleBytes: Data
    let embedder: String
    let chunkRevision: Int
}

public struct SourceEmbeddingSnapshot: Sendable {
    public let sourceID: SourceID
    public let activeVersionID: SourceMarkdownVersionID?
    public let body: String
    public let title: String
    let identity: SourceEmbeddingIdentity

    var text: String { body.isEmpty ? title : "\(title)\n\n\(body)" }
}

public enum SourceEmbeddingPublication: Equatable, Sendable {
    case published
    case alreadyCurrent
    case superseded
    case deleted
    case modelMismatch
}

public enum SourceEmbeddingWorkKind: Sendable {
    /// Missing legacy vectors and sources whose vectors a model cutover cleared.
    case upgrade
    /// Ordinary tracked work. Certificate comparison also catches missed hints.
    case recovery
    /// Tracked work eligible when the model becomes ready, including cutover.
    case readiness
}
