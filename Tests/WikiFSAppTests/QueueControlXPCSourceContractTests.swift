#if os(macOS)
import Foundation
import Testing

/// Source contract for the queue lane controls' gRPC move: `PauseQueue`,
/// `ResumeQueue`, `HaltQueue`, and `CancelAllInFlight` route through the
/// gRPC queue-command client for every queue kind — including extraction —
/// and no longer reference the XPC workload client. Assertions run on
/// comment-stripped source, so a matching line cannot live in a comment.
///
/// The XPC workload client itself stays: `waitForCompletion` still rides it
/// (the event-stream slice owns that seam), so the contract also pins that
/// the remaining call is the wait, not a regression of a lane control.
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

    @Test func workloadClientKeepsOnlyTheCompletionWait() throws {
        let source = try Self.proxySource()
        // The completion wait stays on the XPC workload client (the
        // event-stream slice owns moving it).
        #expect(source.contains("workloadClient.waitForCompletion"))
        // And nothing else on the proxy calls the workload client: the
        // count of workload-client call sites is exactly the wait.
        let callSites = source.matches(of: /workloadClient\.[A-Za-z]+/).count
        #expect(callSites == 1)
    }
}
#endif
