#if os(macOS)
import Foundation
import Testing
import WikiDaemonGRPC
@testable import wikid

/// The gRPC-Web daemon flags (plans/application-server-grpc-web.md Step 4):
/// a run without the new flags behaves exactly as today; every invalid
/// combination fails at startup with the typed error; the caller credential
/// map loads from the flag or the environment and rejects ambiguity.
@Suite("GRPC-Web daemon flags", .serialized, .timeLimit(.minutes(4)))
struct GRPCWebFlagTests {

    private static let credentialEnvironment = [
        "WIKID_APPLICATION_API_PROXY_CREDENTIAL": "proxy-secret",
    ]

    /// A mode-0600 callers file in the project's gitignored tmp/ directory.
    private static func writeCallersFile(_ contents: String, mode: Int = 0o600) throws -> String {
        let directory = URL(fileURLWithPath: "tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("grpc-web-callers-\(UUID().uuidString).conf")
        try contents.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: mode], ofItemAtPath: path.path)
        return path.path
    }

    @Test("A run without the new flags behaves exactly as today")
    func noNewFlags() throws {
        // Nothing enabled: no listener at all.
        #expect(try ApplicationAPISetup.parse(
            arguments: [], environment: Self.credentialEnvironment) == nil)
        // The application listener enabled without the gRPC-Web flags: the
        // setup carries no gRPC-Web port and no caller map.
        let setup = try ApplicationAPISetup.parse(
            arguments: ["--serve-application-api"], environment: Self.credentialEnvironment)
        #expect(setup != nil)
        #expect(setup?.grpcWebPort == nil)
        #expect(setup?.grpcWebCallerCredentials == nil)
    }

    @Test("The gRPC-Web flag without the application API fails with the typed error")
    func grpcWebRequiresApplicationAPI() {
        #expect(throws: ApplicationAPISetup.SetupError.grpcWebRequiresApplicationAPI) {
            _ = try ApplicationAPISetup.parse(
                arguments: ["--grpc-web-port", "8080"],
                environment: Self.credentialEnvironment)
        }
    }

    @Test("An invalid gRPC-Web port fails with the typed error")
    func invalidGrpcWebPort() {
        #expect(throws: ApplicationAPISetup.SetupError.invalidGrpcWebPortFlag(raw: "not-a-port")) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "not-a-port",
                    "--grpc-web-callers", "/tmp/callers",
                ],
                environment: Self.credentialEnvironment)
        }
        #expect(throws: ApplicationAPISetup.SetupError.invalidGrpcWebPortFlag(raw: "(missing)")) {
            _ = try ApplicationAPISetup.parse(
                arguments: ["--serve-application-api", "--grpc-web-port"],
                environment: Self.credentialEnvironment)
        }
        #expect(throws: ApplicationAPISetup.SetupError.invalidGrpcWebPortFlag(raw: "99999")) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "99999",
                    "--grpc-web-callers", "/tmp/callers",
                ],
                environment: Self.credentialEnvironment)
        }
    }

    @Test("The gRPC-Web port without the caller map fails with the typed error")
    func grpcWebPortWithoutCallers() {
        #expect(throws: ApplicationAPISetup.SetupError.grpcWebPortWithoutCallers) {
            _ = try ApplicationAPISetup.parse(
                arguments: ["--serve-application-api", "--grpc-web-port", "8080"],
                environment: Self.credentialEnvironment)
        }
    }

    @Test("The gRPC-Web port with the caller map parses both, flag and environment paths")
    func validSetupParses() throws {
        let callersPath = try Self.writeCallersFile("browser:browser-secret\nphone:phone-secret\n")
        defer {
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(atPath: callersPath)
        }

        // The flag path.
        let byFlag = try ApplicationAPISetup.parse(
            arguments: [
                "--serve-application-api", "--grpc-web-port", "8080",
                "--grpc-web-callers", callersPath,
            ],
            environment: Self.credentialEnvironment)
        #expect(byFlag?.grpcWebPort == 8080)
        #expect(byFlag?.grpcWebCallerCredentials?.assertedLogin(forPresented: "browser-secret") == "browser")
        #expect(byFlag?.grpcWebCallerCredentials?.assertedLogin(forPresented: "phone-secret") == "phone")

        // The environment path.
        let byEnvironment = try ApplicationAPISetup.parse(
            arguments: ["--serve-application-api", "--grpc-web-port", "0"],
            environment: Self.credentialEnvironment.merging(
                ["WIKID_GRPC_WEB_CALLERS_FILE": callersPath]) { _, new in new })
        #expect(byEnvironment?.grpcWebPort == 0)
        #expect(byEnvironment?.grpcWebCallerCredentials != nil)
    }

    @Test("An ambiguous caller map (one secret to two logins) fails startup")
    func ambiguousCallersFile() throws {
        let callersPath = try Self.writeCallersFile("alice:shared-secret\nbob:shared-secret\n")
        defer {
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(atPath: callersPath)
        }
        #expect(throws: ApplicationAPISetup.SetupError.invalidCallersFile(
            path: callersPath, reason: "ambiguousSecret")) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "8080",
                    "--grpc-web-callers", callersPath,
                ],
                environment: Self.credentialEnvironment)
        }
    }

    @Test("A callers file the map rejects fails startup with the typed error")
    func malformedCallersFile() throws {
        let callersPath = try Self.writeCallersFile("no-separator-here\n")
        defer {
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(atPath: callersPath)
        }
        let worldReadable = try Self.writeCallersFile("browser:secret\n", mode: 0o644)
        defer {
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(atPath: worldReadable)
        }
        // An unreadable path.
        #expect(throws: ApplicationAPISetup.SetupError.callersFileUnreadable(path: "/nonexistent")) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "8080",
                    "--grpc-web-callers", "/nonexistent",
                ],
                environment: Self.credentialEnvironment)
        }
        // A group- or world-readable file.
        #expect(throws: ApplicationAPISetup.SetupError.callersFileTooOpen(path: worldReadable)) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "8080",
                    "--grpc-web-callers", worldReadable,
                ],
                environment: Self.credentialEnvironment)
        }
        // A line the map rejects.
        #expect(throws: ApplicationAPISetup.SetupError.invalidCallersFile(
            path: callersPath, reason: "malformedLine(1)")) {
            _ = try ApplicationAPISetup.parse(
                arguments: [
                    "--serve-application-api", "--grpc-web-port", "8080",
                    "--grpc-web-callers", callersPath,
                ],
                environment: Self.credentialEnvironment)
        }
    }

    @Test("Startup and shutdown order: the web listener starts after readiness and stops first")
    func startupAndShutdownOrder() async throws {
        // The daemon's wiring starts the gRPC-Web listener only after the
        // application listener reports readiness; this test asserts the
        // listener-API contract that wiring depends on: an ephemeral-port
        // application listener is discoverable at readiness, the gRPC-Web
        // listener binds only against that discovered port, and stop()
        // takes the gRPC-Web listener down first.
        let callersPath = try Self.writeCallersFile("browser:browser-secret\n")
        defer {
            // swiftlint:disable:next silent_try_optional
            try? FileManager.default.removeItem(atPath: callersPath)
        }
        let setup = try ApplicationAPISetup.parse(
            arguments: [
                "--serve-application-api", "--grpc-web-port", "0",
                "--grpc-web-callers", callersPath,
            ],
            environment: Self.credentialEnvironment)
        let parsedSetup = try #require(setup)

        // The real provider shape is irrelevant here; the authorization
        // path never admits this fixture's calls.
        let proxy = TrustedProxyAuthenticator(
            configuration: .init(sharedCredential: "unused"))
        let provider = WikiApiServiceProvider(
            authorizer: WikiApiAuthorizer(authenticatingWith: proxy),
            principal: { caller in .init(login: caller.login) },
            reads: .init())
        let applicationListener = ApplicationServerListener(
            configuration: .init(port: parsedSetup.port), wikiAPIProvider: provider)
        try applicationListener.start()
        try await applicationListener.waitUntilServing(timeout: .seconds(10))
        // The wiring's rule: the upstream port is the DISCOVERED one.
        let discoveredPort = try #require(applicationListener.listeningPort())

        let webConfiguration = GRPCWebListener.Configuration(
            port: parsedSetup.grpcWebPort ?? 0,
            applicationAPIPort: discoveredPort,
            proxyCredential: parsedSetup.proxyCredential,
            callerCredentials: try #require(parsedSetup.grpcWebCallerCredentials))
        let webListener = GRPCWebListener(configuration: webConfiguration)
        try webListener.start()
        try await webListener.waitUntilServing(timeout: .seconds(10))
        #expect(webListener.listeningPort() != nil)
        #expect(webListener.isServing)

        // The shutdown order: the gRPC-Web listener stops BEFORE the
        // application listener does.
        await webListener.stop()
        #expect(!webListener.isServing)
        await applicationListener.stop()
        #expect(!applicationListener.isServing)
    }
}
#endif
