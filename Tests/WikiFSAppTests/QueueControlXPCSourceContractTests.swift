#if os(macOS)
import Foundation
import Testing

/// Source contract for the queue lane controls' gRPC move: `PauseQueue`,
/// `ResumeQueue`, `HaltQueue`, and `CancelAllInFlight` route through the
/// gRPC queue-command client for every queue kind — including extraction —
/// and no longer reference the XPC workload client. Assertions run on
/// comment-stripped source, so a matching line cannot live in a comment.
///
/// The queue engine proxy owns the completion wait through its event stream,
/// so the contract pins exactly one wait call on that affected path.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct QueueControlXPCSourceContractTests {

    static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/WikiFSAppTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
    }

    static func proxySource() throws -> String {
        try codeWithoutComments(String(
            contentsOf: repoRoot()
                .appendingPathComponent("Sources/WikiFS/Queue/GRPCQueueEngineProxy.swift"),
            encoding: .utf8))
    }

    /// The source with `//` comment text removed, so a containment or count
    /// assertion cannot be satisfied by a matching comment. The strip is
    /// deliberately simple and errs strict: a string literal containing
    /// `//` on the same line loses its tail, which can only remove matches,
    /// never fabricate one.
    static func codeWithoutComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                let text = String(line)
                guard let range = text.range(of: "//") else { return text }
                return String(text[..<range.lowerBound])
            }
            .joined(separator: "\n")
    }

    @Test func laneControlsRouteThroughGRPCOnly() throws {
        let source = try Self.proxySource()
        // The four controls call the gRPC queue-command client...
        #expect(source.contains("queueCommands.cancelAllInFlight()"))
        #expect(source.contains("queueCommands.pause(queue)"))
        #expect(source.contains("queueCommands.resume(queue)"))
        #expect(source.contains("queueCommands.halt(queue)"))
        // ...and none of them touches the XPC workload client.
        #expect(!source.contains("workloadClient.cancelAllInFlight"))
        #expect(!source.contains("workloadClient.pause"))
        #expect(!source.contains("workloadClient.resume"))
        #expect(!source.contains("workloadClient.halt"))
    }

    @Test func queueEngineProxyKeepsOneCompletionWait() throws {
        let source = try Self.proxySource()
        // The proxy's gRPC event-stream wait resolves the item's completion.
        #expect(source.contains("func waitForCompletion(of id: QueueItem.ID) async throws"))
        #expect(source.contains("for await event in stream"))
        // The affected path has one call to the completion wait; the deadline
        // overload delegates to it rather than adding another wait mechanism.
        let callSites = source.matches(of: /waitForCompletion\(of: id\)/).count
        #expect(callSites == 1)
    }
}
#endif
