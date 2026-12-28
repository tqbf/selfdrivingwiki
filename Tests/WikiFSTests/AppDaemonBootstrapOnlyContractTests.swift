#if os(macOS)
import Foundation
import Testing

/// Source contract: the post-cutover XPC surface. The workload contract is
/// gRPC (plans/app-daemon-wire-contract.md); XPC carries the gRPC endpoint
/// admission, the env-gated signed-extractor probe, and the health-check
/// liveness read ONLY. This suite pins the exact selector set so a removed
/// workload selector cannot quietly return to the XPC route: a new app→
/// daemon workload belongs on the gRPC contract, never here.
@Suite("App Daemon bootstrap-only contract")
struct AppDaemonBootstrapOnlyContractTests {

    static func repoRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func protocolSource() throws -> String {
        try String(
            contentsOf: repoRoot()
                .appendingPathComponent("Sources/WikiDaemonContract/WikiDaemonProtocol.swift"),
            encoding: .utf8)
    }

    /// The XPC selector surface: func declarations INSIDE the
    /// `WikiDaemonProtocol` protocol block only (the file also declares the
    /// Codable probe structs). Comment-stripped by construction: only real
    /// `func name(` declarations match.
    static func selectors(from source: String) -> [String] {
        guard let start = source.range(of: "public protocol WikiDaemonProtocol"),
              let end = source.range(of: "public struct SignedWikiD")
        else { return [] }
        let body = source[start.upperBound ..< end.lowerBound]
        return body.matches(of: /func\s+([a-z][A-Za-z0-9]*)\(/)
            .compactMap { String($0.output.1) }
    }

    /// The exact allowed XPC surface after the workload cutover:
    /// - `grpcAdmission` — credential issuance for the gRPC endpoint.
    /// - `runSignedExtractorProbe` — the env-gated test-only probe.
    /// - `queueSnapshot` — the daemon's lightweight liveness read: the app's
    ///   health check sends this one real XPC message and awaits the reply
    ///   (see `WikiDaemonConnection.healthCheck`); it carries no workload
    ///   duty. Adding ANY other selector requires a contract-level
    ///   justification in the plan doc.
    static let allowedSelectors: Set<String> = [
        "grpcAdmission",
        "runSignedExtractorProbe",
        "queueSnapshot",
    ]

    @Test("the XPC protocol declares exactly the allowed surface")
    func selectorSetIsExactlyTheAllowedSurface() throws {
        let source = try Self.protocolSource()
        let selectors = Set(Self.selectors(from: source))
        if selectors != Self.allowedSelectors {
            let detail = "the XPC surface must be exactly \(Self.allowedSelectors.sorted()); "
                + "found \(selectors.sorted()) — a removed workload selector "
                + "returned, or a new XPC workload was added (belongs on gRPC)"
            struct SelectorSetViolation: Error { let detail: String }
            Issue.record(SelectorSetViolation(detail: detail))
        }
    }

    @Test("the reverse event-sink protocol is gone")
    func deliverEventSinkIsGone() throws {
        let source = try Self.protocolSource()
        #expect(!source.contains("WikiDaemonEventSink"))
        #expect(!source.contains("deliverEvent"))
        // And no app or daemon source registers or implements the sink.
        let wikidSource = (try? String(
            contentsOf: Self.repoRoot()
                .appendingPathComponent("Sources/wikid/main.swift"),
            encoding: .utf8)) ?? ""
        #expect(!wikidSource.contains("registerEventSink"))
        #expect(!wikidSource.contains("WikiDaemonEventSink"))
    }

    @Test("the admission selector carries no workload payload")
    func admissionIsPayloadFree() throws {
        let source = try Self.protocolSource()
        // The admission selector + its wire structs are the ONLY new XPC
        // surface; the whole admission section (selector doc comment
        // through the wire file) must stay free of workload vocabulary.
        let grpcRange = source.range(of: "func grpcAdmission(")
        #expect(grpcRange != nil)
        if let range = grpcRange {
            // The admission DECLARATION only (bounded by the protocol's
            // end): legacy workload selectors and the event-sink protocol
            // after it are audited elsewhere, not here.
            let protocolEnd = source.range(
                of: "public struct SignedWikiD",
                range: range.lowerBound ..< source.endIndex)
            let upperBound = protocolEnd?.lowerBound ?? source.endIndex
            let lines = source[range.lowerBound ..< upperBound]
                .split(separator: "\n", omittingEmptySubsequences: false)
            var declaration = ""
            for line in lines.dropFirst() {
                if line.trimmingCharacters(in: .whitespaces).hasPrefix("func ")
                    && !line.contains("grpcAdmission") {
                    break
                }
                declaration += line + "\n"
            }
            for forbidden in ["operation", "family", "wikiID", "queue", "chat"] {
                #expect(
                    !declaration.lowercased().contains(forbidden),
                    "admission declaration must stay free of '\(forbidden)'")
            }
        }
        // The wire structs themselves: assert the admission reply's FIELD
        // inventory — endpoint + bootstrap only, never a workload payload.
        let wire = (try? String(
            contentsOf: AppDaemonBootstrapOnlyContractTests.repoRoot()
                .appendingPathComponent(
                    "Sources/WikiDaemonContract/DaemonGRPCAdmissionWire.swift"),
            encoding: .utf8)) ?? ""
        for required in [
            "socketPath", "bootstrapCredentialHex", "daemonInstanceID",
            "bootstrapValidForSeconds", "endpointAvailable",
        ] {
            #expect(wire.contains(required), "admission wire missing \(required)")
        }
        for forbidden in ["operation", "pageID", "queueItem", "chatID", "store"] {
            #expect(
                !wire.lowercased().contains(forbidden.lowercased()),
                "admission wire must stay free of '\(forbidden)'")
        }
    }
}
#endif
