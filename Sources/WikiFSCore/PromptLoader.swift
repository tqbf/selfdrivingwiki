import Foundation
import WikiFSTypes

/// Loads prompt markdown from `Resources/Prompts`. Edit the canonical files in
/// `prompts/` and run `make prompts` to sync the SwiftPM resources.
enum GeneratedPrompts {
    private static let cache = Cache()

    private static func load(_ name: String) -> String {
        cache.load(name, in: .main, fallbackBundle: swiftPMResourceBundle)
    }

    // Do not call Bundle.module: SwiftPM's generated accessor traps if the
    // bundle itself is absent. Signed products embed it in Contents/Resources;
    // SwiftPM command-line products keep it beside the executable or test bundle.
    private static var swiftPMResourceBundle: Bundle? {
        let bundleName = "WikiFS_WikiFSCore.bundle"
        let main = Bundle.main
        // SwiftPM tests can load this code from an XCTest bundle while the
        // main bundle belongs to the test runner.
        let codeBundle = Bundle(for: BundleAnchor.self)
        let directories = [main.resourceURL, main.bundleURL,
                           codeBundle.resourceURL, codeBundle.bundleURL,
                           codeBundle.bundleURL.deletingLastPathComponent(),
                           main.executableURL?.deletingLastPathComponent(),
                           main.bundleURL.deletingLastPathComponent()]
        return directories.lazy.compactMap { directory in
            directory.flatMap { Bundle(url: $0.appendingPathComponent(bundleName)) }
        }.first
    }

    private final class BundleAnchor {}

    struct Cache: Sendable {
        private let contents = PortableLock(initialState: [String: String]())

        /// Cache only real prompt text. Retry lookup and reading after failures.
        func load(_ name: String, in bundle: Bundle, fallbackBundle: @autoclosure () -> Bundle? = nil) -> String {
            contents.withLock { cached in
                if let content = cached[name] { return content }

                func promptURL(in bundle: Bundle) -> URL? {
                    bundle.url(forResource: name, withExtension: "md", subdirectory: "Prompts")
                        ?? bundle.url(forResource: name, withExtension: "md")
                }

                let fallback = "[Prompt unavailable: \(name).md]"
                guard let url = promptURL(in: bundle) ?? fallbackBundle().flatMap({ promptURL(in: $0) }) else {
                    DebugLog.config("ERROR: GeneratedPrompts cannot find '\(name).md' from \(bundle.bundleURL.path); using placeholder. Check Package.swift resources and build.sh.")
                    return fallback
                }
                do {
                    let content = try String(contentsOf: url, encoding: .utf8)
                    cached[name] = content
                    return content
                } catch {
                    DebugLog.config("ERROR: GeneratedPrompts cannot load '\(name).md' from \(url); using placeholder. \(error)")
                    return fallback
                }
            }
        }
    }

    static var systemPromptDefault: String { load("system-prompt-default") }
    static var wikiIndexDefault: String { load("wiki-index-default") }
    static var ingestWriteRule: String { load("ingest-write-rule") }
    static var footnoteConclusionsRule: String { load("footnote-conclusions-rule") }
    static var answerCitationRule: String { load("answer-citation-rule") }
    static var digesterPrompt: String { load("digester-prompt") }
    static var extractionSystem: String { load("extraction-system") }
    static var extractionInstruction: String { load("extraction-instruction") }
    static var sourceReaderDescription: String { load("source-reader-description") }
    static var dontRediscoverLeaf: String { load("dont-rediscover-leaf") }
    static var wikiTreeRender: String { load("wiki-tree-render") }
    static var ingestSingleTask: String { load("ingest-single-task") }
    static var ingestCuratorTask: String { load("ingest-curator-task") }
    static var queryTask: String { load("query-task") }
    static var chat: String { load("chat") }
    static var lintTask: String { load("lint-task") }
    static var lintPageTask: String { load("lint-page-task") }
    static var ingestPlanner: String { load("ingest-planner") }
    static var ingestExecutor: String { load("ingest-executor") }
    static var ingestFinalizer: String { load("ingest-finalizer") }
    static var chatTitleTask: String { load("chat-title-task") }
    static var transcriptCleanup: String { load("transcript-cleanup") }
}

/// Public prompt text for callers outside WikiFSCore (the daemon's
/// summarizer-backed title generator). `GeneratedPrompts` stays module-internal.
public enum PublicPrompts {
    /// System prompt for the one-shot chat-title generation session
    /// (`prompts/chat-title-task.md`).
    public static var chatTitleTask: String { GeneratedPrompts.chatTitleTask }
    /// System prompt for the one-shot transcript-cleanup session
    /// (`prompts/transcript-cleanup.md`, issue #1379). Runs on the
    /// dedicated transcript-cleanup stage after a raw transcript lands.
    public static var transcriptCleanup: String { GeneratedPrompts.transcriptCleanup }
}
