import Foundation
import Testing
@testable import WikiFSCore

struct PromptLoaderTests {
    private let name = "fixture-prompt"
    private let placeholder = "[Prompt unavailable: fixture-prompt.md]"

    @Test func missingPromptReturnsPlaceholder() throws {
        try withBundle { bundle in
            let cache = GeneratedPrompts.Cache()
            #expect(cache.load(name, in: bundle) == placeholder)
        }
    }

    @Test func bundledPromptIsReadVerbatim() throws {
        let content = "# Fixture\n\nPrompt text.\n"
        try withBundle(prompt: Data(content.utf8)) { bundle in
            #expect(GeneratedPrompts.Cache().load(name, in: bundle) == content)
        }
    }

    @Test func invalidUTF8ReturnsPlaceholder() throws {
        try withBundle(prompt: Data([0xFF])) { bundle in
            #expect(GeneratedPrompts.Cache().load(name, in: bundle) == placeholder)
        }
    }

    @Test func missingPromptIsRetriedAndSuccessIsCached() throws {
        let content = "Prompt became available.\n"
        let cache = GeneratedPrompts.Cache()
        try withBundle { emptyBundle in
            #expect(cache.load(name, in: emptyBundle) == placeholder)
            try withBundle(prompt: Data(content.utf8)) { availableBundle in
                #expect(cache.load(name, in: emptyBundle, fallbackBundle: availableBundle) == content)
            }
            #expect(cache.load(name, in: emptyBundle) == content)
        }
    }

    private func withBundle(prompt: Data? = nil, _ body: (Bundle) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PromptLoader-\(UUID()).bundle", isDirectory: true)
        let contents = directory.appendingPathComponent("Contents", isDirectory: true)
        let prompts = contents.appendingPathComponent("Resources/Prompts", isDirectory: true)
        try FileManager.default.createDirectory(at: prompts, withIntermediateDirectories: true)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { Issue.record("Could not remove prompt fixture: \(error)") }
        }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "org.selfdrivingwiki.test.\(UUID())", "CFBundlePackageType": "BNDL"],
            format: .xml, options: 0
        )
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        if let prompt { try prompt.write(to: prompts.appendingPathComponent("\(name).md")) }
        try body(#require(Bundle(url: directory)))
    }
}
