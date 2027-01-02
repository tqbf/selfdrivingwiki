#if os(macOS)
import Foundation
import Testing
import WebKit
import WikiFSCore
@testable import WikiFS
@testable import WikiFSEngine

/// Tests for `BlobSchemeHandler` — the `WKURLSchemeHandler` that serves source
/// blob bytes from SQLite to the WKWebView via `wiki-blob://source/<id>`
/// (Phase 4a, AC.5).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct BlobSchemeHandlerTests {

    private static let completionTimeout: Duration = .seconds(10)

    private func tempStore() throws -> GRDBWikiStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wikifs-blob-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try GRDBWikiStore(databaseURL: dir.appendingPathComponent("WikiFS.sqlite"))
    }

    /// A lock-protected completion signal shared with the timeout task.
    private final class CompletionSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<Void, Error>?
        private var wasSignaled = false

        func wait() async throws {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if wasSignaled {
                    lock.unlock()
                    continuation.resume()
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }
        }

        func signal(_ result: Result<Void, any Error>) {
            lock.lock()
            guard !wasSignaled else {
                lock.unlock()
                return
            }
            wasSignaled = true
            let continuation = continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result)
        }
    }

    /// A minimal `WKURLSchemeTask` mock that captures the response + data.
    private final class MockSchemeTask: NSObject, WKURLSchemeTask {
        let request: URLRequest
        var receivedResponse: URLResponse?
        var receivedData = Data()
        var didFinishCalled = false
        private let completion = CompletionSignal()

        init(url: URL) {
            self.request = URLRequest(url: url)
            super.init()
        }

        func didReceive(_ response: URLResponse) { receivedResponse = response }
        func didReceive(_ data: Data) { receivedData.append(data) }

        func didFinish() {
            didFinishCalled = true
            completion.signal(.success(()))
        }

        func didFailWithError(_ error: any Error) {
            completion.signal(.failure(error))
        }

        @MainActor func awaitCompletion(timeout: Duration) async throws {
            let completion = completion
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask {
                    try await withTaskCancellationHandler {
                        try await completion.wait()
                    } onCancel: {
                        completion.signal(.failure(CancellationError()))
                    }
                }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw CompletionTimeoutError()
                }
                _ = try await group.next()
                group.cancelAll()
            }
        }

        private struct CompletionTimeoutError: Error, CustomStringConvertible {
            var description: String { "Timed out waiting for WKURLSchemeTask completion" }
        }
    }

    @Test func servesKnownSourceBytesAndMIME() async throws {
        let store = try tempStore()
        let imageData = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A])  // PNG header bytes
        let source: SourceSummary = try store.addSource(filename: "photo.png", data: imageData,
                                          mimeType: "image/png")
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let handler = BlobSchemeHandler(store: model)
        let url = URL(string: "wiki-blob://source/\(source.id.rawValue)")!
        let task = MockSchemeTask(url: url)

        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        #expect(task.didFinishCalled)
        let http = task.receivedResponse as? HTTPURLResponse
        #expect(http?.statusCode == 200)
        #expect(http?.value(forHTTPHeaderField: "Content-Type") == "image/png")
        #expect(task.receivedData == imageData)
    }

    @Test func returns404ForUnknownId() async throws {
        let store = try tempStore()
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let handler = BlobSchemeHandler(store: model)
        let url = URL(string: "wiki-blob://source/01HNOSUCHSOURCE00000000")!
        let task = MockSchemeTask(url: url)

        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        #expect(task.didFinishCalled)
        let http = task.receivedResponse as? HTTPURLResponse
        #expect(http?.statusCode == 404)
        #expect(task.receivedData.isEmpty)
    }

    @Test func servesBytelessSourceAsEmpty200() async throws {
        let store = try tempStore()
        // Add a source with empty data (byteless) — the store allows this.
        let source = try store.addSource(filename: "empty.txt", data: Data(),
                                         mimeType: "text/plain")
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let handler = BlobSchemeHandler(store: model)
        let url = URL(string: "wiki-blob://source/\(source.id.rawValue)")!
        let task = MockSchemeTask(url: url)

        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        #expect(task.didFinishCalled)
        let http = task.receivedResponse as? HTTPURLResponse
        #expect(http?.statusCode == 200)
        #expect(task.receivedData.isEmpty)
    }

    @Test func returns404ForMalformedURL() async throws {
        let store = try tempStore()
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let handler = BlobSchemeHandler(store: model)
        // Missing host ("source") or empty path.
        let url = URL(string: "wiki-blob:///")!
        let task = MockSchemeTask(url: url)

        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        #expect(task.didFinishCalled)
        let http = task.receivedResponse as? HTTPURLResponse
        #expect(http?.statusCode == 404)
    }

    // MARK: - Exact-version route (renderer admission, AC.6)

    @Test func exactVersionRouteServesPinnedBytesAndMIME() async throws {
        let store = try tempStore()
        let original = Data("version-one-bytes".utf8)
        let source = try store.addSource(filename: "doc.txt", data: original, mimeType: "text/plain")
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let v1 = try #require(try store.activeContentVersion(sourceID: source.id))
        let handler = BlobSchemeHandler(store: model)
        let url = URL(string: "wiki-blob://source-version/\(v1.id.rawValue)")!
        let task = MockSchemeTask(url: url)
        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        let http = task.receivedResponse as? HTTPURLResponse
        #expect(task.didFinishCalled)
        #expect(http?.statusCode == 200)
        #expect(http?.value(forHTTPHeaderField: "Content-Type") == "text/plain")
        #expect(task.receivedData == original)
    }

    @Test func exactVersionRouteNeverSubstitutesHEAD() async throws {
        let store = try tempStore()
        let original = Data("version-one-bytes".utf8)
        let source = try store.addSource(filename: "doc.txt", data: original, mimeType: "text/plain")
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()

        let v1 = try #require(try store.activeContentVersion(sourceID: source.id))

        // HEAD moves forward: a new content version becomes active.
        let replacement = Data("version-two-bytes".utf8)
        _ = try store.appendContentVersion(sourceID: source.id, data: replacement, mimeType: "text/plain")
        let v2 = try #require(try store.activeContentVersion(sourceID: source.id))
        #expect(v1.id != v2.id)

        // The compatibility HEAD route serves the new bytes…
        let headTask = MockSchemeTask(url: URL(string: "wiki-blob://source/\(source.id.rawValue)")!)
        BlobSchemeHandler(store: model).serve(headTask)
        try await headTask.awaitCompletion(timeout: Self.completionTimeout)
        #expect(headTask.receivedData == replacement)

        // …but the exact-version route still serves v1's pinned bytes and MIME.
        let pinnedTask = MockSchemeTask(url: URL(string: "wiki-blob://source-version/\(v1.id.rawValue)")!)
        BlobSchemeHandler(store: model).serve(pinnedTask)
        try await pinnedTask.awaitCompletion(timeout: Self.completionTimeout)
        let pinnedHTTP = pinnedTask.receivedResponse as? HTTPURLResponse
        #expect(pinnedTask.didFinishCalled)
        #expect(pinnedHTTP?.statusCode == 200)
        #expect(pinnedTask.receivedData == original)
        #expect(pinnedHTTP?.value(forHTTPHeaderField: "Content-Type") == "text/plain")
    }

    @Test func exactVersionRouteReturns404ForUnknownVersion() async throws {
        let store = try tempStore()
        let model = WikiStoreModel(store: store)
        await model.bootstrapFromStore()
        let handler = BlobSchemeHandler(store: model)
        let task = MockSchemeTask(url: URL(string: "wiki-blob://source-version/01HNOSUCHVERSION000000")!)

        handler.serve(task)
        try await task.awaitCompletion(timeout: Self.completionTimeout)

        let http = task.receivedResponse as? HTTPURLResponse
        #expect(task.didFinishCalled)
        #expect(http?.statusCode == 404)
        #expect(task.receivedData.isEmpty)
    }
}
#endif
