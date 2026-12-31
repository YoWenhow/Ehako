import XCTest
import Foundation
import ErosCore
import ErosPersistence
import ErosServices

private actor HistoryTagRepository: GalleryRepository {
    var count = 0
    var fail = false
    var hold = false
    var japaneseTitle: String? = "豊かな原題"
    var gate: CheckedContinuation<Void,Never>?
    func configure(fail: Bool = false, hold: Bool = false, japaneseTitle: String? = "豊かな原題") {
        self.fail = fail
        self.hold = hold
        self.japaneseTitle = japaneseTitle
    }
    func waiting() -> Bool { gate != nil }
    func release() { gate?.resume(); gate=nil }
    func detail(request:GalleryRequest) async throws -> GalleryDetail {
        count += 1
        if hold { await withCheckedContinuation { gate=$0 } }
        if fail { throw AppError.transport(code:-1009) }
        return try GalleryDetail(summary:GallerySummary(reference:request.reference,title:"Enriched",pageCount:NonnegativeCount(3)),tags:[TagGroup(namespace:"artist",tags:["sample"])],sourceTitles:GallerySourceTitles(gn:"Enriched",gj:japaneseTitle))
    }
    func list(request:GalleryListRequest) throws -> PagedResult<GallerySummary> { throw AppError.notFound }
    func readerPages(request:ReaderPagesRequest) throws -> PagedResult<ReaderPage> { throw AppError.notFound }
}

/// Hold the final scope recheck after a history snapshot has been read.
private actor HistoryReadGate: SessionProvider {
    private var state: SessionState
    private var calls = 0
    private var held: CheckedContinuation<Void, Never>?
    private let holdAt: Int
    private let failAt: Int?
    init(_ scope: SessionScope, holdAt: Int = 2, failAt: Int? = nil) {
        self.failAt = failAt
        state = SessionState(scope: scope, authentication: .authenticated)
        self.holdAt = holdAt
    }
    var waiting: Bool { held != nil }
    func current() async throws -> SessionState {
        calls += 1
        if calls == failAt { throw AppError.storageFull }
        if calls == holdAt { await withCheckedContinuation { held = $0 } }
        return state
    }
    func release(as newScope: SessionScope? = nil) {
        if let newScope { state = SessionState(scope: newScope, authentication: .authenticated) }
        held?.resume()
        held = nil
    }
}

private actor HistorySearchGate: SessionProvider {
    private var state: SessionState
    private var fail = false
    private var suspendNext = false
    private var held: CheckedContinuation<Void, Never>?
    init(_ scope: SessionScope) { state = .init(scope: scope, authentication: .authenticated) }
    var waiting: Bool { held != nil }
    func changeScope(_ scope: SessionScope) { state = .init(scope: scope, authentication: .authenticated) }
    func failOnce(hold: Bool) { fail = true; suspendNext = hold }
    func release() { held?.resume(); held = nil }
    func current() async throws -> SessionState {
        if fail {
            fail = false
            if suspendNext { await withCheckedContinuation { held = $0 } }
            throw AppError.storageFull
        }
        return state
    }
}

@MainActor final class HistoryTests: XCTestCase {
    func seed(_ db: SQLiteDatabase, scope: StorageScope, id: Int64 = 42, time: Double = 100, index: Int = 2) async throws {
        let gid = try GalleryID(id)
        let summary = try GallerySummary(reference: GalleryReference(key: GalleryKey(site: scope.site, galleryID: gid), token: SensitiveText("synthetic")), title: "Synthetic history", pageCount: NonnegativeCount(30))
        try await db.saveGallery(summary, scope: scope)
        try await db.saveProgress(ReadingProgress(scope: scope, galleryID: gid, index: PageIndex(index), fraction: UnitFraction(0.45), readingMode: .vertical, updatedAt: Date(timeIntervalSince1970: time)))
    }
    private func waitForHistory(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else { throw AppError.notFound }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func testUnchangedSearchSurvivesResubscriptionReorderingAndRetainsLastPage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = HistoryViewModel(database: db, sessions: provider, scope: scope)
        for i in 1...24 { try await seed(db, scope: scope.storage, id: Int64(i), time: Double(i)) }
        await model.load()
        await model.search("history")
        XCTAssertEqual(model.results.count, 24)
        let version = model.searchRevision
        for _ in 0..<3 {
            let before = model.metadataPass
            let task = Task { await model.observeProgress() }
            try await waitForHistory { model.metadataPass != before && !model.loading }
            XCTAssertNil(model.error)
            task.cancel()
            await task.value
            XCTAssertEqual(model.searchRevision, version)
            XCTAssertTrue(model.searchComplete("history"))
            XCTAssertEqual(model.results.count, 24)
        }
        try await seed(db, scope: scope.storage, id: 1, time: 50, index: 8)
        await model.load()
        XCTAssertEqual(model.searchRevision, version)
        XCTAssertEqual(model.results.first?.id.value, 1)
        XCTAssertEqual(model.results.first?.progress.index.value, 8)
        await model.remove(try GalleryID(1))
        XCTAssertFalse(model.results.contains { $0.id.value == 1 })
        await model.search("history")
        XCTAssertEqual(model.results.count, 23)
        await model.clear()
        XCTAssertTrue(model.items.isEmpty && model.results.isEmpty)
        await db.close()
    }

    func testSearchFailureRetryAndLateErrorCannotReportEmptyOrEraseNewResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 1)
        let provider = HistorySearchGate(scope)
        try await seed(db, scope: scope.storage)
        let model = HistoryViewModel(database: db, sessions: provider, scope: scope)
        await model.load()
        await provider.failOnce(hold: false)
        await model.search("synthetic")
        XCTAssertEqual(model.searchFailure, .storageFull)
        XCTAssertFalse(model.searchComplete("synthetic"))
        XCTAssertEqual(model.items.count, 1)
        await model.search("synthetic")
        XCTAssertNil(model.searchFailure)
        XCTAssertEqual(model.results.count, 1)
        await provider.failOnce(hold: true)
        let late = Task { await model.search("absent") }
        try await waitForHistory { await provider.waiting }
        XCTAssertFalse(model.searchComplete("absent"))
        await model.search("history")
        await provider.release()
        await late.value
        XCTAssertTrue(model.searchComplete("history"))
        XCTAssertNil(model.searchFailure)
        XCTAssertEqual(model.results.count, 1)
        let delayed = Task { await model.search("absent", delay: .seconds(10)) }
        try await waitForHistory { model.searching }
        XCTAssertFalse(model.searchComplete("absent"))
        delayed.cancel()
        await model.search("")
        await delayed.value
        XCTAssertEqual(model.results.count, 1)
        await provider.changeScope(try scope.advanced())
        await model.search("history")
        XCTAssertEqual(model.error, .staleSession)
        XCTAssertTrue(model.results.isEmpty && model.items.isEmpty)
        await db.close()
    }

    func testHistoryResubscriptionReadsLatestAcrossSitesAndIgnoresOtherAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = HistoryViewModel(database: db, sessions: sessions, scope: scope)
        try await seed(db, scope: scope.storage, index: 0)
        try await seed(db, scope: scope.storage, id: 43, time: 150)
        await model.load()
        XCTAssertEqual(model.items.map(\.id.value), [43, 42])
        let ex = StorageScope(accountID: scope.storage.accountID, site: .ex)
        try await seed(db, scope: ex, time: 200, index: 2)
        let watch = Task { await model.observeProgress() }
        defer { watch.cancel() }
        try await waitForHistory { model.items.first?.progress.scope == ex && !model.loading }
        XCTAssertEqual(model.items.map(\.id.value), [42, 43])
        XCTAssertEqual(model.items.first?.progress.index.value, 2)
        let pass = model.metadataPass
        try await seed(db, scope: StorageScope(accountID: AccountID(UUID()), site: .ex), time: 300, index: 3)
        await db.close()
        await watch.value
        XCTAssertEqual(model.metadataPass, pass)
        XCTAssertNil(model.error)
    }

    func testCommittedMutationWithFailedRefreshRetriesOnlyRead() async throws {
        for clear in [false,true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
            defer { try? FileManager.default.removeItem(at:root) }
            let db = try SQLiteDatabase(url:root.appendingPathComponent("history.sqlite"))
            let scope = SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
            try await seed(db,scope:scope.storage)
            let gate = HistoryReadGate(scope,holdAt:0,failAt:3)
            let model = HistoryViewModel(database:db,sessions:gate,scope:scope)
            if clear { await model.clear() }
            else { await model.remove(try GalleryID(42)) }
            XCTAssertEqual(model.error,.storageFull)
            XCTAssertEqual(model.committedChange,clear ? .cleared : .removed)
            let empty = try await db.accountProgressList(account:scope.storage.accountID)
            XCTAssertTrue(empty.isEmpty)
            try await seed(db,scope:scope.storage,id:42,time:200,index:7)
            await model.load()
            XCTAssertNil(model.committedChange)
            XCTAssertEqual(model.items.map(\.progress.index.value),[7])
            await db.close()
        }
    }

    func testHistoryResubscriptionDuringRemovalSeesLaterProgress() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        try await seed(db, scope: scope.storage)
        try await seed(db, scope: scope.storage, id: 43, index: 1)
        // Delay the final session check after the removal has read the remaining history.
        let gate = HistoryReadGate(scope, holdAt: 4)
        let model = HistoryViewModel(database: db, sessions: gate, scope: scope)
        let removed = try GalleryID(42)
        let removal = Task { await model.remove(removed) }
        try await waitForHistory { await gate.waiting }
        try await seed(db, scope: scope.storage, id: 43, time: 200, index: 7)
        let watch = Task { await model.observeProgress() }
        defer { watch.cancel() }
        do {
            try await waitForHistory { model.items.first?.progress.index.value == 7 }
        } catch { XCTFail("The new subscription missed the committed final page") }
        await gate.release()
        await removal.value
        XCTAssertEqual(model.items.map(\.progress.index.value), [7])
        XCTAssertFalse(model.changing)
        await db.close()
    }

    func testFinalSaveDuringHistoryReadIsObservedWithoutReopening() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let gate = HistoryReadGate(scope)
        let model = HistoryViewModel(database: db, sessions: gate, scope: scope)
        try await seed(db, scope: scope.storage, index: 0)
        let watch = Task { await model.observeProgress() }
        defer { watch.cancel() }
        try await waitForHistory { await gate.waiting }
        let gid = try GalleryID(42)
        let time = ContinuousClock.now
        let value = try ReadingProgress(scope: scope.storage, galleryID: gid, index: PageIndex(2),
            fraction: UnitFraction(0), readingMode: .leftToRight, updatedAt: Date())
        let saved = try await db.saveAccountProgress(value, observedAt: time)
        XCTAssertTrue(saved)
        await gate.release()
        try await waitForHistory { model.items.first?.progress.index.value == 2 && !model.loading }
        try await db.removeAccountProgress(galleryID: gid, account: scope.storage.accountID)
        let stale = try await db.saveAccountProgress(value, observedAt: time)
        XCTAssertFalse(stale)
        try await waitForHistory { model.items.isEmpty && !model.loading }
        try await seed(db, scope: scope.storage, id: 43)
        try await waitForHistory { model.items.first?.id.value == 43 && !model.loading }
        try await db.clearAccountProgress(account: scope.storage.accountID)
        try await waitForHistory { model.items.isEmpty && !model.loading }
        watch.cancel()
        await watch.value
        try await seed(db, scope: scope.storage, id: 44)
        XCTAssertTrue(model.items.isEmpty)
        await db.close()
    }

    func testCancelledOrSupersededHistoryReadCannotPublishOldRows() async throws {
        for cancelled in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let db = try SQLiteDatabase(url: root.appendingPathComponent("history.sqlite"))
            let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
            let gate = HistoryReadGate(scope)
            let model = HistoryViewModel(database: db, sessions: gate, scope: scope)
            try await seed(db, scope: scope.storage)
            let watch = Task { await model.observeProgress() }
            defer { watch.cancel() }
            try await waitForHistory { await gate.waiting }
            if cancelled { watch.cancel() }
            await gate.release(as: cancelled ? nil : try scope.advanced())
            try await waitForHistory { !model.loading }
            XCTAssertTrue(model.items.isEmpty)
            XCTAssertEqual(model.error, cancelled ? nil : .staleSession)
            await db.close()
            await watch.value
        }
    }

    func testLegacyTagsPersistWithoutChangingProgressOrRepeatingRequests() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let db=try SQLiteDatabase(url:root.appendingPathComponent("db.sqlite"))
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
        try await seed(db,scope:scope.storage,index:18)
        let provider=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)), repo=HistoryTagRepository()
        let model=HistoryViewModel(database:db,sessions:provider,scope:scope,repository:repo)
        await model.load(); let old=model.items[0].progress, id=model.items[0].id
        XCTAssertTrue(model.isAwaitingMetadata(for: model.items[0]))
        model.requestMetadata(id); model.requestMetadata(id)
        for _ in 0..<100 where model.items[0].summary.listTags == nil { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertEqual(model.items[0].summary.listTags?.first?.tags,["sample"])
        XCTAssertEqual(model.items[0].progress,old); XCTAssertEqual(model.items[0].summary.pageCount?.value,30)
        XCTAssertEqual(model.items[0].displayTitle,"豊かな原題"); XCTAssertEqual(model.items[0].summary.title,"Enriched")
        XCTAssertFalse(model.isAwaitingMetadata(for: model.items[0]))
        await model.load(); model.requestMetadata(id)
        let count=await repo.count; XCTAssertEqual(count,1)
        XCTAssertEqual(model.items[0].summary.listTags?.first?.tags,["sample"])
        model.stopMetadata(); await db.close()
    }
    func testTagFailurePreservesHistoryAndExplicitReloadCanRetry() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let db=try SQLiteDatabase(url:root.appendingPathComponent("db.sqlite"))
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
        try await seed(db,scope:scope.storage)
        try await seed(db,scope:scope.storage,id:43)
        let provider=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)), repo=HistoryTagRepository()
        await repo.configure(fail:true)
        let model=HistoryViewModel(database:db,sessions:provider,scope:scope,repository:repo)
        await model.load(); let old=model.items[0], id=old.id
        XCTAssertTrue(model.items.allSatisfy { model.isAwaitingMetadata(for: $0) })
        model.requestMetadata(id)
        model.requestMetadata(model.items[1].id)
        for _ in 0..<100 where model.metadataFailures.isEmpty { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertTrue(model.metadataFailures.contains(id)); XCTAssertEqual(model.items[0].summary,old.summary); XCTAssertEqual(model.items[0].progress,old.progress)
        XCTAssertTrue(model.items.allSatisfy { !model.isAwaitingMetadata(for: $0) })
        model.requestMetadata(id); let count=await repo.count; XCTAssertEqual(count,1)
        await repo.configure(); await model.load(); model.requestMetadata(id)
        for _ in 0..<100 where model.items[0].summary.listTags == nil { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertNotNil(model.items[0].summary.listTags); model.stopMetadata(); await db.close()
    }
    func testOfflineHistoryKeepsSavedTitleUntilReloadThenResolvesMissingJapanese() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try SQLiteDatabase(url: root.appendingPathComponent("db.sqlite"))
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        try await seed(db, scope: scope.storage)
        let online = SessionState(scope: scope, authentication: .authenticated)
        let provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated, permitsNetwork: false))
        let repo = HistoryTagRepository()
        let model = HistoryViewModel(database: db, sessions: provider, scope: scope, repository: repo,
            metadataNetworkAvailable: nil)
        await model.load()
        let entry = try XCTUnwrap(model.items.first)
        XCTAssertFalse(model.isAwaitingMetadata(for: entry))
        model.requestMetadata(entry.id)

        await provider.update(online)
        await model.load()
        XCTAssertTrue(model.isAwaitingMetadata(for: entry))
        model.requestMetadata(entry.id)
        model.setMetadataNetworkAvailability(false)
        XCTAssertFalse(model.isAwaitingMetadata(for: entry))
        model.requestMetadata(entry.id)

        model.setMetadataNetworkAvailability(true)
        model.requestMetadata(entry.id)
        let offlineRequests = await repo.count
        XCTAssertEqual(offlineRequests, 0)
        XCTAssertEqual(model.items.first?.displayTitle, "Synthetic history")

        await repo.configure(hold: true, japaneseTitle: nil)
        await model.load()
        XCTAssertTrue(model.isAwaitingMetadata(for: entry))
        model.requestMetadata(entry.id)
        for _ in 0..<100 {
            if await repo.waiting() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.isAwaitingMetadata(for: entry))
        await repo.release()
        for _ in 0..<100 where model.items.first?.summary.sourceTitles == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let resolved = try XCTUnwrap(model.items.first)
        XCTAssertFalse(model.isAwaitingMetadata(for: resolved))
        XCTAssertNil(resolved.summary.sourceTitles?.gj)
        XCTAssertEqual(resolved.displayTitle, "Enriched")
        XCTAssertEqual(resolved.progress, entry.progress)
        model.stopMetadata()
        await db.close()
    }

    func testCancelledAndStaleTagResponsesCannotWriteBack() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let db=try SQLiteDatabase(url:root.appendingPathComponent("db.sqlite"))
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
        try await seed(db,scope:scope.storage)
        let provider=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)), repo=HistoryTagRepository()
        await repo.configure(hold:true)
        let model=HistoryViewModel(database:db,sessions:provider,scope:scope,repository:repo)
        await model.load(); let id=model.items[0].id
        model.requestMetadata(id)
        for _ in 0..<100 { if await repo.waiting() { break }; try await Task.sleep(for:.milliseconds(5)) }
        await provider.update(SessionState(scope:try scope.advanced(),authentication:.guest))
        model.stopMetadata(); await repo.release()
        try await Task.sleep(for:.milliseconds(20))
        let saved=try await db.gallery(galleryID:id,scope:scope.storage)
        XCTAssertNil(saved?.listTags); XCTAssertNil(saved?.sourceTitles); XCTAssertEqual(model.items[0].summary.title,"Synthetic history")
        await db.close()
    }
    func testTitlesAreEnrichedWithExistingTagsAndPersistAcrossReload() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let db=try SQLiteDatabase(url:root.appendingPathComponent("db.sqlite"))
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
        try await seed(db,scope:scope.storage,index:18)
        let prior=try await db.gallery(galleryID:GalleryID(42),scope:scope.storage)
        let old=try XCTUnwrap(prior)
        let tagged=try GallerySummary(reference:old.reference,title:old.title,pageCount:old.pageCount,listTags:[TagGroup(namespace:"language",tags:["japanese"])])
        try await db.saveGallery(tagged,scope:scope.storage)
        let provider=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)),repo=HistoryTagRepository()
        let model=HistoryViewModel(database:db,sessions:provider,scope:scope,repository:repo)
        await model.load()
        let progress=model.items[0].progress,id=model.items[0].id
        XCTAssertEqual(model.items[0].displayTitle,"Synthetic history")
        model.requestMetadata(id);model.requestMetadata(id)
        for _ in 0..<100 where model.items[0].summary.sourceTitles == nil { try await Task.sleep(for:.milliseconds(5)) }
        XCTAssertEqual(model.items[0].displayTitle,"豊かな原題")
        XCTAssertEqual(model.items[0].summary.title,"Enriched")
        XCTAssertEqual(model.items[0].progress,progress)
        XCTAssertEqual(model.items[0].summary.pageCount?.value,30)
        await model.load();model.requestMetadata(id)
        XCTAssertEqual(model.items[0].displayTitle,"豊かな原題")
        let count=await repo.count;XCTAssertEqual(count,1)
        model.stopMetadata();await db.close()
    }

    func testHeldTitleResponseCannotWriteAfterHistoryReload() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let db=try SQLiteDatabase(url:root.appendingPathComponent("db.sqlite"))
        let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
        try await seed(db,scope:scope.storage)
        let provider=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated)),repo=HistoryTagRepository()
        await repo.configure(hold:true)
        let model=HistoryViewModel(database:db,sessions:provider,scope:scope,repository:repo)
        await model.load();let id=model.items[0].id
        model.requestMetadata(id)
        for _ in 0..<100 { if await repo.waiting() { break };try await Task.sleep(for:.milliseconds(5)) }
        await model.load()
        await repo.release()
        try await Task.sleep(for:.milliseconds(20))
        let saved=try await db.gallery(galleryID:id,scope:scope.storage)
        XCTAssertNil(saved?.sourceTitles)
        XCTAssertEqual(model.items[0].displayTitle,"Synthetic history")
        model.stopMetadata();await db.close()
    }

    func testDedupLatestOrderingAndColdReopenRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
        let provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let url = root.appendingPathComponent("db.sqlite"), db = try SQLiteDatabase(url: root.appendingPathComponent("db.sqlite"))
        try await seed(db, scope: scope.storage); try await seed(db, scope: scope.storage, id: 43, time: 200)
        let ex = StorageScope(accountID: scope.storage.accountID, site: .ex)
        try await seed(db, scope: ex, time: 300, index: 18)
        await db.close()
        let reopened = try SQLiteDatabase(url: url)
        let history = HistoryViewModel(database: reopened, sessions: provider, scope: scope)
        await history.load()
        XCTAssertNil(history.error); XCTAssertEqual(history.items.map(\.id.value), [42, 43])
        XCTAssertEqual(history.items.first?.progress.index.value, 18)
        XCTAssertEqual(history.items.first?.progress.fraction.value, 0.45)
        XCTAssertEqual(history.items.first?.progress.readingMode, .vertical)
        XCTAssertEqual(history.items.first?.summary.reference.key.site, .eh)
        let position = try await reopened.accountProgress(galleryID: GalleryID(42), account: scope.storage.accountID)
        XCTAssertEqual(position?.index.value, 18)
        await reopened.close()
    }
    func testScopedDeleteClearAndStaleSessionCannotModify() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = StorageScope(accountID: AccountID(UUID()), site: .eh)
        let scope = SessionScope(storage: storage, generation: 1)
        let other = StorageScope(accountID: storage.accountID, site: .ex)
        let foreign = StorageScope(accountID: AccountID(UUID()), site: .eh)
        let db = try SQLiteDatabase(url: root.appendingPathComponent("db.sqlite"))
        for partition in [storage, other, foreign] { try await seed(db, scope: partition); try await seed(db, scope: partition, id: 43) }
        let provider = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let history = HistoryViewModel(database: db, sessions: provider, scope: scope)
        await history.load(); XCTAssertEqual(history.items.count, 2)
        await history.remove(try GalleryID(42)); XCTAssertEqual(history.items.map(\.id.value), [43])
        await history.clear(); XCTAssertTrue(history.items.isEmpty)
        let otherSiteRows = try await db.progressList(scope: other)
        let foreignRows = try await db.progressList(scope: foreign)
        XCTAssertTrue(otherSiteRows.isEmpty)
        XCTAssertEqual(foreignRows.count, 2)
        let gallery = try await db.gallery(galleryID: GalleryID(42), scope: storage); XCTAssertNotNil(gallery)
        try await seed(db, scope: storage)
        await history.load(); XCTAssertEqual(history.items.count, 1)
        await provider.update(SessionState(scope: try scope.advanced(), authentication: .guest))
        await history.clear(); XCTAssertEqual(history.error, .staleSession); XCTAssertTrue(history.items.isEmpty)
        let untouched = try await db.progressList(scope: storage); XCTAssertEqual(untouched.count, 1)
        await db.close()
    }
}
