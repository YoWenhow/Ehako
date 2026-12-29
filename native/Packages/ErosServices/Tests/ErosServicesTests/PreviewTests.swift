import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
import Synchronization
import ErosCore
import ErosServices
@testable import ErosNetworking

private final class PreviewSizeProtocol: URLProtocol {
    static let hosts = Mutex([String]())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!
        Self.hosts.withLock { $0.append(url.host!) }
        let mirror = url.host == "ehgt.org"
        let oversized = mirror || url.lastPathComponent.contains("-primary-")
        let headers = oversized ? ["Content-Length": "12582913", "Content-Type": "image/webp"] : ["Content-Type": "text/html"]
        let response = HTTPURLResponse(url: url, statusCode: oversized ? 200 : 403, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if oversized {
            // A small valid fixture would bypass a receiver that only checks actual size after completion.
            client?.urlProtocol(self, didLoad: Data("RIFFsyntheticWEBP".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private actor PreviewTransport: HTTPTransport {
    let status: Int
    var requests: [HTTPRequest] = []
    init(status: Int = 403) { self.status = status }
    func send(request: HTTPRequest) throws -> HTTPResponse {
        requests.append(request)
        let mirror = request.url.host == "ehgt.org" || request.url.host == "abcdefghij.hath.network"
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: mirror ? 200 : status,
            headers: ["Content-Type": mirror ? "image/webp" : "text/html"],
            body: mirror ? Data("RIFFsyntheticWEBP".utf8) : Data("<html>denied</html>".utf8), finalURL: request.url)
    }
}

@MainActor final class PreviewTests: XCTestCase {
    let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
    let url = URL(string: "https://s.exhentai.org/w/ab/cde/12345-synthetic.webp")!
    func testProductionPreviewTransportRejectsDeclaredOversizeOnPrimaryAndFallback() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PreviewSizeProtocol.self]
        let policy = PreviewImageLoader.productionPolicy
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: policy,
                                        transport: URLSessionTransport(policy: policy, configuration: config))
        for file in ["12345-primary-fixture.webp", "12345-fallback-fixture.webp"] {
            PreviewSizeProtocol.hosts.withLock { $0.removeAll() }
            let input = url.deletingLastPathComponent().appendingPathComponent(file)
            XCTAssertNotNil(PreviewImageLoader.publicMirror(for: input))
            do { _ = try await loader.load(url: input, scope: scope); XCTFail("Expected the preview transfer limit") }
            catch { XCTAssertEqual(error as? AppError, .unsupportedContent) }
            let expected = file.contains("-primary-") ? ["s.exhentai.org"] : ["s.exhentai.org", "ehgt.org"]
            XCTAssertEqual(PreviewSizeProtocol.hosts.withLock { $0 }, expected)
        }
    }

    func testKnownStaticMirrorAndUnsafePaths() throws {
        XCTAssertEqual(PreviewImageLoader.publicMirror(for: url)?.absoluteString, "https://ehgt.org/w/ab/cde/12345-synthetic.webp")
        let legacy = "https://s.exhentai.org/t/ab/cd/" + String(repeating: "a", count: 40) + "-1-2-3-jpg.jpg"
        XCTAssertEqual(PreviewImageLoader.publicMirror(for: URL(string: legacy)!)?.path, String(URL(string: legacy)!.path.dropFirst(2)))
        for value in ["https://s.exhentai.org/g/42/token/", "https://s.exhentai.org/uconfig.php", url.absoluteString + "?secret=value", "https://s.exhentai.org.evil.invalid/w/ab/cde/12345-synthetic.webp", "http://s.exhentai.org/w/ab/cde/12345-synthetic.webp", "https://s.exhentai.org:444/w/ab/cde/12345-synthetic.webp"] {
            XCTAssertNil(PreviewImageLoader.publicMirror(for: URL(string: value)!))
        }
    }
    func test403UsesStaticMirrorWithoutCredentialHeadersAndCaches() async throws {
        let transport = PreviewTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
        let data = try await loader.load(url: url, scope: scope)
        let cached = try await loader.load(url: url, scope: scope)
        XCTAssertEqual(data, cached)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.url.host), ["s.exhentai.org", "ehgt.org"])
        XCTAssertTrue(requests.allSatisfy { $0.headers.keys.allSatisfy { !["cookie", "authorization"].contains($0.lowercased()) } })
    }
    func testAuthenticationErrorDoesNotTryAnotherHost() async {
        let transport = PreviewTransport(status: 401), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .guest))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
        do { _ = try await loader.load(url: url, scope: scope); XCTFail() }
        catch { XCTAssertEqual(error as? AppError, .authenticationRequired) }
        let count = await transport.requests.count; XCTAssertEqual(count, 1)
    }
    func testHathSpriteLoadsDirectlyWithoutMirroringOrCredentials() async throws {
        let transport = PreviewTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
        let sprite = URL(string: "https://abcdefghij.hath.network/c2/syntheticSignature/42-0.webp")!
        _ = try await loader.load(url: sprite, scope: scope)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1); XCTAssertEqual(requests.first?.url, sprite)
        XCTAssertNil(PreviewImageLoader.publicMirror(for: sprite))
        XCTAssertTrue(requests.allSatisfy { $0.headers.keys.allSatisfy { !["cookie", "authorization"].contains($0.lowercased()) } })
    }
    func testOldScopeCannotReadCachedPreview() async throws {
        let transport = PreviewTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
        _ = try await loader.load(url: url, scope: scope)
        await sessions.update(SessionState(scope: try scope.advanced(), authentication: .guest))
        do { _ = try await loader.load(url: url, scope: scope); XCTFail() }
        catch { XCTAssertEqual(error as? AppError, .staleSession) }
    }
    func testCompressedCacheEvictsLRUInsteadOfFlushingEveryPreview() async throws {
        let transport = PreviewTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy,
            transport: transport, cacheMaximumBytes: 100, cacheMaximumCount: 2)
        let urls = (0..<3).map { URL(string: "https://abcdefghij.hath.network/c2/syntheticSignature/42-\($0).webp")! }
        _ = try await loader.load(url: urls[0], scope: scope)
        _ = try await loader.load(url: urls[1], scope: scope)
        _ = try await loader.load(url: urls[0], scope: scope)
        _ = try await loader.load(url: urls[2], scope: scope)
        _ = try await loader.load(url: urls[0], scope: scope)
        let before = await transport.requests.count; XCTAssertEqual(before, 3)
        _ = try await loader.load(url: urls[1], scope: scope)
        let after = await transport.requests.count; XCTAssertEqual(after, 4)
    }
    func testCompressedByteBudgetPreservesRecentItemAndClearRefetches() async throws {
        let transport = PreviewTransport(), sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let bytes = Data("RIFFsyntheticWEBP".utf8).count
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy,
            transport: transport, cacheMaximumBytes: bytes * 2, cacheMaximumCount: 100)
        let urls = (0..<3).map { URL(string: "https://abcdefghij.hath.network/c2/syntheticSignature/42-\($0).webp")! }
        for url in urls { _ = try await loader.load(url: url, scope: scope) }
        _ = try await loader.load(url: urls[1], scope: scope)
        let before = await transport.requests.count; XCTAssertEqual(before, 3)
        await loader.clearCache()
        _ = try await loader.load(url: urls[1], scope: scope)
        let after = await transport.requests.count; XCTAssertEqual(after, 4)
    }
    func testDecodedCacheScopeValidationRejectsOldGenerationAndSite() async throws {
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: PreviewTransport())
        try await loader.validate(scope: scope)
        await sessions.update(SessionState(scope: try scope.advanced(), authentication: .authenticated))
        do { try await loader.validate(scope: scope); XCTFail() }
        catch { XCTAssertEqual(error as? AppError, .staleSession) }
        let other = SessionScope(storage: StorageScope(accountID: scope.storage.accountID, site: .eh), generation: scope.generation)
        do { try await loader.validate(scope: other); XCTFail() }
        catch { XCTAssertEqual(error as? AppError, .staleSession) }
    }

}

extension PreviewTests {
    func testLocalOnlyPreviewReadsOwnedCacheButStartsNoNetworkOrMirror() async throws {
        let transport=PreviewTransport(),sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.needsVerification,permitsNetwork:false))
        let loader=PreviewImageLoader(sessions:sessions,policy:PreviewImageLoader.productionPolicy,transport:transport)
        do{_=try await loader.load(url:url,scope:scope);XCTFail()}catch AppError.authenticationRequired{}catch{XCTFail()}
        let initial=await transport.requests.count;XCTAssertEqual(initial,0)
        await sessions.update(SessionState(scope:scope,authentication:.authenticated))
        let online=try await loader.load(url:url,scope:scope),count=await transport.requests.count
        await sessions.update(SessionState(scope:scope,authentication:.needsVerification,permitsNetwork:false))
        let cached=try await loader.load(url:url,scope:scope);XCTAssertEqual(cached,online)
        let final=await transport.requests.count;XCTAssertEqual(final,count)
    }
}

private actor PreviewReadGate: SessionProvider {
    private var state: SessionState
    private let pauseAt: Int
    private var held: CheckedContinuation<Void, Never>?
    private(set) var reads = 0

    init(scope: SessionScope, pauseAt: Int) {
        state = SessionState(scope: scope, authentication: .authenticated)
        self.pauseAt = pauseAt
    }
    func current() async -> SessionState {
        reads += 1
        if reads == pauseAt { await withCheckedContinuation { held = $0 } }
        return state
    }
    func release(as next: SessionState? = nil) {
        if let next { state = next }
        held?.resume()
        held = nil
    }
}

private actor HeldPreviewTransport: HTTPTransport {
    private var held: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    private(set) var cancelled = false
    func send(request: HTTPRequest) async throws -> HTTPResponse {
        calls += 1
        let index = calls
        if index == 1 {
            await withTaskCancellationHandler {
                await withCheckedContinuation { held = $0 }
            } onCancel: {
                Task { await self.markCancelled() }
            }
        }
        return try HTTPResponse(requestID: request.id, scope: request.scope, status: 200,
            headers: ["Content-Type": "image/webp"], body: Data("RIFFsyntheticWEBP\(index)".utf8), finalURL: request.url)
    }
    private func markCancelled() { cancelled = true }
    func release() { held?.resume(); held = nil }
}

extension PreviewTests {
    private func waitForPreview(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            if ContinuousClock.now > deadline { throw AppError.notFound }
            await Task.yield()
        }
    }

    func testConcurrentMissJoinsBeforeSecondSessionReadAndOneConsumerCanLeave() async throws {
        let sessions = PreviewReadGate(scope: scope, pauseAt: 2)
        let transport = HeldPreviewTransport()
        let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
        let first = Task { try await loader.load(url: url, scope: scope) }
        try await waitForPreview { await sessions.reads == 2 }
        let other = Task { try await loader.load(url: url, scope: scope) }
        try await waitForPreview { await sessions.reads >= 3 }
        await sessions.release()
        try await waitForPreview { await transport.calls > 0 }
        first.cancel()
        await transport.release()
        do { _ = try await first.value; XCTFail("Cancelled subscriber returned data") }
        catch is CancellationError {}
        let bytes = try await other.value
        let count = await transport.calls, cancelled = await transport.cancelled
        XCTAssertEqual(count, 1)
        XCTAssertFalse(cancelled)
        XCTAssertEqual(bytes, Data("RIFFsyntheticWEBP1".utf8))
    }

    func testScopeChangeOrOfflineAtDispatchStartsNoTransfer() async throws {
        for state in [SessionState(scope: try scope.advanced(), authentication: .authenticated),
                      SessionState(scope: scope, authentication: .needsVerification, permitsNetwork: false)] {
            let sessions = PreviewReadGate(scope: scope, pauseAt: 2)
            let transport = PreviewTransport()
            let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
            let task = Task { try await loader.load(url: url, scope: scope) }
            try await waitForPreview { await sessions.reads == 2 }
            await sessions.release(as: state)
            do { _ = try await task.value; XCTFail() }
            catch { XCTAssertEqual(error as? AppError, state.scope == scope ? .authenticationRequired : .staleSession) }
            let requests = await transport.requests
            XCTAssertTrue(requests.isEmpty)
        }
    }

    func testClearBeforeRegistrationOrAtCacheCommitRejectsLateData() async throws {
        for pause in [1, 3] {
            let sessions = PreviewReadGate(scope: scope, pauseAt: pause)
            let transport = PreviewTransport()
            let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
            let target = try XCTUnwrap(PreviewImageLoader.publicMirror(for: url))
            let task = Task { try await loader.load(url: target, scope: scope) }
            try await waitForPreview { await sessions.reads == pause }
            await loader.clearCache()
            await sessions.release()
            do { _ = try await task.value; XCTFail() } catch is CancellationError {}
            _ = try await loader.load(url: target, scope: scope)
            let count = await transport.requests.count
            XCTAssertEqual(count, pause == 1 ? 1 : 2)
        }
    }

    func testCancelLastOrClearThenLateCompletionCannotReplaceNewerWork() async throws {
        for clear in [true, false] {
            let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let transport = HeldPreviewTransport()
            let loader = PreviewImageLoader(sessions: sessions, policy: PreviewImageLoader.productionPolicy, transport: transport)
            let task = Task { try await loader.load(url: url, scope: scope) }
            try await waitForPreview { await transport.calls == 1 }
            if clear { await loader.clearCache() } else { task.cancel() }
            try await waitForPreview { await transport.cancelled }
            let fresh = try await loader.load(url: url, scope: scope)
            await transport.release()
            do { _ = try await task.value; XCTFail() } catch {}
            let cached = try await loader.load(url: url, scope: scope)
            let calls = await transport.calls
            XCTAssertEqual(fresh, Data("RIFFsyntheticWEBP2".utf8))
            XCTAssertEqual(cached, fresh)
            XCTAssertEqual(calls, 2)
        }
    }
}
