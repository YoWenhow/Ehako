import Foundation
import Testing
import ErosCore
import ErosServices

private actor AvatarFetch {
    private var gate: CheckedContinuation<Void, Never>?
    private(set) var calls = 0
    func read(_ png: Data, pause: Bool = false) async -> Data {
        calls += 1
        if pause { await withCheckedContinuation { gate = $0 } }
        return png
    }
    func wait() async { while gate == nil { await Task.yield() } }
    func resume() { gate?.resume(); gate = nil }
}

struct ForumAvatarCacheTests {
    private let owner = AccountID(UUID())
    private let id = ProfileID(UUID())
    private var scope: SessionScope { SessionScope(storage: StorageScope(accountID: owner, site: .eh), generation: 1) }
    private func profile(_ path: String?, id: ProfileID? = nil) throws -> ProfileRecord {
        try ProfileRecord(id: id ?? self.id, displayName: "Sample", accountID: owner, selectedSite: .eh,
            credentialReference: CredentialReference(UUID()), createdAt: Date(),
            avatarURL: path.flatMap { URL(string: "https://forums.e-hentai.org/uploads/" + $0) })
    }

    @Test func existingFileChecksIdentitySourceAndSize() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ForumAvatarCache(applicationSupport: root) { $0.first == 1 }
        let a = try profile("a"), b = try profile("b")
        let png = Data([1, 2])
        let fetched = AvatarFetch()
        let other = try profile("a", id: ProfileID(UUID()))
        let empty = try profile(nil)
        let stranger = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        await cache.save(png, profile: a)
        let file = root.appendingPathComponent("ForumAvatars/" + id.value.uuidString + ".plist")
        #expect(FileManager.default.fileExists(atPath: file.path))
        let hit = await cache.thumbnail(for: a, scope: scope) { _ in await fetched.read(Data()) }
        #expect(hit == png)
        let denied = await cache.thumbnail(for: a, scope: stranger) { _ in await fetched.read(png) }
        let absent = await cache.thumbnail(for: empty, scope: scope) { _ in await fetched.read(png) }
        #expect(denied == nil && absent == nil)
        #expect(await fetched.calls == 0)
        for miss in [other, b] {
            let value = await cache.thumbnail(for: miss, scope: scope) { _ in await fetched.read(Data([0])) }
            #expect(value == nil)
        }
        try Data([0]).write(to: file)
        let fallback = await cache.thumbnail(for: a, scope: scope) { _ in await fetched.read(png) }
        #expect(fallback == png)
        #expect(await fetched.calls == 3)
        await cache.save(Data(repeating: 1, count: 65537), profile: a)
        let retained = await cache.thumbnail(for: a, scope: scope) { _ in nil }
        #expect(retained == png)
    }

    @Test func cancelledRowDoesNotCancelAnotherAndOldSourceCannotRefill() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = ForumAvatarCache(applicationSupport: root) { !$0.isEmpty }
        let a = try profile("a"), b = try profile("b")
        let queue = AvatarFetch()
        let first = Task { await cache.thumbnail(for: a, scope: scope) { _ in await queue.read(Data([1]), pause: true) } }
        await queue.wait()
        let second = Task { await cache.thumbnail(for: a, scope: scope) { _ in await queue.read(Data([2])) } }
        first.cancel()
        await queue.resume()
        #expect(await first.value == nil)
        #expect(await second.value == Data([1]))
        #expect(await queue.calls == 1)

        let stale = Task { await cache.thumbnail(for: b, scope: scope) { _ in await queue.read(Data([3]), pause: true) } }
        await queue.wait()
        await cache.cancel()
        let latest = await cache.thumbnail(for: a, scope: scope) { _ in nil }
        await queue.resume()
        #expect(await stale.value == nil)
        #expect(latest == Data([1]))
        let current = await cache.thumbnail(for: a, scope: scope) { _ in nil }
        #expect(current == Data([1]))
    }
}
