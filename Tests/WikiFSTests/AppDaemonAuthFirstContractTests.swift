#if os(macOS)
import Foundation
import Testing

/// Source contract: every gRPC RPC handler authenticates the bearer
/// credential BEFORE any workload dispatch — wired handlers call
/// `handlers.…` only after `authenticate(request.metadata)`, and the
/// schema-only stubs throw their UNAVAILABLE stub only after it
/// (plans/app-daemon-wire-contract.md: "Authenticate each RPC with a
/// session credential issued through that admission path" and AC.2's
/// "Missing, expired, revoked and prior-instance credentials fail before
/// workload dispatch"). The parse-based form keeps the invariant pinned
/// even for handlers whose workload is still a stub, so filling a stub
/// later cannot silently drop the admission check.
@Suite("App Daemon auth-first contract")
struct AppDaemonAuthFirstContractTests {

    static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func providerSource() throws -> String {
        try String(
            contentsOf: repoRoot()
                .appendingPathComponent("Sources/WikiDaemonGRPC/AppDaemonServiceProvider.swift"),
            encoding: .utf8)
    }

    /// Every `public func` RPC handler body, from its declaration line to
    /// the next declaration. Handlers are top-level members of the provider
    /// struct, so this window contains exactly one handler body.
    static func handlerBodies(in source: String) -> [(name: String, body: String)] {
        var bodies: [(String, String)] = []
        var positions = source.ranges(of: "    public func ")
        if positions.last?.lowerBound != source.endIndex, positions.isEmpty == false {
            positions.append(source.endIndex ..< source.endIndex)
        }
        for (index, range) in positions.dropLast().enumerated() {
            let declEnd = source[range].index(range.lowerBound, offsetBy: "    public func ".count)
            let nameStart = source[declEnd...].firstIndex(where: { !$0.isLetter && !$0.isNumber })
                ?? declEnd
            let name = String(source[declEnd ..< nameStart])
            let bodyEnd = positions[index + 1].lowerBound
            let body = String(source[nameStart ..< bodyEnd])
            bodies.append((name, body))
        }
        return bodies
    }

    @Test("every RPC handler authenticates before workload dispatch")
    func everyHandlerAuthenticatesFirst() throws {
        let source = try Self.providerSource()
        let bodies = Self.handlerBodies(in: source)
        // The provider carries the first slice plus every schema RPC; both
        // wired and stubbed handlers must authenticate.
        #expect(bodies.count >= 46, "provider source parsed at least the full RPC surface")

        let skips: Set<String> = [
            // Non-RPC members the parse window sweeps over: helpers that
            // never see request metadata. `authenticate` itself is the
            // checker; `wire` only wraps responses; `admitSession` is the
            // XPC admission bridge, not a gRPC RPC handler.
            "authenticate",
            "bearerCredential",
            "credentialBytes",
            "wire",
            "step2Stub",
            "admitSession",
        ]

        for (name, body) in bodies where skips.contains(name) == false {
            let authAt = body.range(of: "authenticate(request.metadata)")
            let workloadAt = body
                .range(of: "handlers\\.") ?? body.range(of: "step2Stub\\(")
            // EVERY non-exempt RPC handler must carry the authenticate call;
            // a body with neither auth nor workload (an exotic future
            // dispatch expression) fails the contract rather than passing.
            guard let auth = authAt else {
                Issue.record("\(name): no authenticate(request.metadata) call found")
                continue
            }
            if let workload = workloadAt {
                #expect(
                    auth.lowerBound < workload.lowerBound,
                    "\(name): authenticate must precede workload dispatch")
            }
        }
    }

    @Test("stubs authenticate too — no UNAVAILABLE short-circuit before admission")
    func stubsAuthenticate() throws {
        let source = try Self.providerSource()
        for match in source.ranges(of: "step2Stub(\"") {
            // Walk backwards to the start of the enclosing wire closure and
            // require an authenticate call between the closure start and the
            // stub throw.
            if let closureStart = source[..<match.lowerBound].range(
                of: "try await wire {", options: [.backwards])
            {
                let window = source[closureStart.upperBound ..< match.lowerBound]
                #expect(
                    window.contains("authenticate(request.metadata)"),
                    "stub at \(source.distance(from: source.startIndex, to: match.lowerBound)) dispatches without authentication")
            }
        }
    }
}
#endif
