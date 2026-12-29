import Foundation
import Observation
import XCTest
import ErosCore
@testable import ErosServices
@testable import ErosPersistence

private final class D09ObservationCounter: @unchecked Sendable {
    private let lock=NSLock()
    private var value=0
    func increment() { lock.withLock { value += 1 } }
    func count() -> Int { lock.withLock { value } }
}
private actor D08Reader: DownloadLibraryReading {
    var value: DownloadLibraryViewSnapshot
    var held=false
    var gate: CheckedContinuation<Void,Never>?
    var failed=false
    var loads=0
    var forces:[Bool]=[]
    init(_ value:DownloadLibraryViewSnapshot) { self.value=value }
    func configure(_ value:DownloadLibraryViewSnapshot? = nil, held:Bool=false, failed:Bool=false) { if let value { self.value=value }; self.held=held; self.failed=failed }
    func waiting() -> Bool { gate != nil }
    func release() { gate?.resume(); gate=nil }
    func count() -> Int { loads }
    func load(target:DownloadLibraryTarget,scope:SessionScope,force:Bool) async throws -> DownloadLibraryViewSnapshot {
        loads += 1; forces.append(force); let captured=value
        if held { held=false; await withCheckedContinuation { gate=$0 } }
        if failed { throw AppError.transport(code:-1) }; return captured
    }
    func saveSort(_ sort:DownloadSort,target:DownloadLibraryTarget,scope:SessionScope) async throws {
        if failed { throw AppError.storageFull }
        value=DownloadLibraryViewSnapshot(target:target,sort:sort,folders:value.folders,counts:value.counts,items:DownloadLibrarySort.sorted(value.items,by:sort))
    }
}
private actor D08Controls: DownloadLibraryControlling {
    var calls:[UUID]=[]
    private var failingIDs: Set<UUID> = []
    func fail(_ id: UUID) { failingIDs.insert(id) }
    var held=false
    var gate:CheckedContinuation<Void,Never>?
    func configureHeld() { held=true }
    func waiting() -> Bool { gate != nil }
    func release() { gate?.resume(); gate=nil }
    func count() -> Int { calls.count }
    func control(_ action:DownloadLibraryControl,id:UUID,scope:SessionScope) async throws {
        calls.append(id)
        if held { held=false; await withCheckedContinuation { gate=$0 } }
        if failingIDs.contains(id) { throw DownloadLibraryError.primaryHasRetainedCopies }
    }
}
private actor BatchStub: DownloadBatchControlling {
    let projection: [UUID: DownloadBatchCandidate]
    var calls: [UUID] = []
    var failSecond = false
    var held: CheckedContinuation<Void, Never>?
    var hold = false
    func configure(hold: Bool = false, failSecond: Bool = false) { self.hold = hold; self.failSecond = failSecond }
    func unblock() { held?.resume(); held = nil }
    init(_ values: [DownloadBatchCandidate]) { projection = Dictionary(uniqueKeysWithValues: values.map { ($0.id, $0) }) }
    func candidates(scope: SessionScope) -> [UUID: DownloadBatchCandidate] { projection }
    func control(_ action: DownloadLibraryControl, id: UUID, scope: SessionScope) { XCTFail("Unexpected single operation") }
    func apply(_ action: DownloadBatchAction, candidate: DownloadBatchCandidate, scope: SessionScope) async throws -> Bool {
        calls.append(candidate.id)
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        if failSecond && calls.count == 2 { throw AppError.storageFull }
        return !failSecond || calls.count != 3
    }
}
private actor D08Tick {
    var gate:CheckedContinuation<Void,Never>?
    func wait() async throws { await withCheckedContinuation { gate=$0 }; try Task.checkCancellation() }
    func waiting() -> Bool { gate != nil }
    func release() { gate?.resume(); gate=nil }
}
@MainActor final class DownloadLibraryViewModelTests: XCTestCase {
    let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
    func item(_ n:Int, artist:String="A") throws -> DownloadLibraryItem {
        let id=UUID(uuidString:String(format:"10000000-0000-0000-0000-%012d",n))!
        let summary=try GallerySummary(reference:GalleryReference(key:GalleryKey(site:.eh,galleryID:GalleryID(Int64(n))),token:SensitiveText("synthetic")),title:"gallery",pageCount:NonnegativeCount(1))
        return try DownloadLibraryItem(jobID:id,owner:scope.storage.accountID,folderID:nil,summary:summary,state:.queued,completedPages:NonnegativeCount(0),totalPages:NonnegativeCount(1),addedAt:DownloadLibraryTimestamp(Int64(n)),firstCompletedAt:nil,completionTimePolicy:.recordFirstObserved,completionTimeOrigin:.unknown,membershipRevision:DownloadLibraryRevision(1),metadataRevision:DownloadLibraryRevision(1),metadata:DownloadLibraryMetadata(artists:[artist],groups:[],state:.complete,sourceSite:.eh,fetchedAt:DownloadLibraryTimestamp(0)))
    }
    func snapshot(_ items:[DownloadLibraryItem],target:DownloadLibraryTarget = .all) -> DownloadLibraryViewSnapshot { .init(target:target,sort:DownloadSort(),folders:[],counts:[.all:items.count,.unfiled:items.count],items:items) }
    private func changing(_ base: DownloadLibraryItem, progress: Int = 0, membership: Int64 = 1,
                          artist: String? = nil) throws -> DownloadLibraryItem {
        let metadata = try artist.map { try DownloadLibraryMetadata(artists: [$0], groups: [], state: .complete,
            sourceSite: .eh, fetchedAt: DownloadLibraryTimestamp(1)) } ?? base.metadata
        return try DownloadLibraryItem(jobID: base.jobID, owner: base.owner, folderID: base.folderID,
            summary: base.summary, state: progress > 0 ? .completed : base.state, completedPages: NonnegativeCount(progress),
            totalPages: base.totalPages, addedAt: base.addedAt, firstCompletedAt: nil, completionTimePolicy: base.completionTimePolicy,
            completionTimeOrigin: .unknown, membershipRevision: DownloadLibraryRevision(membership),
            metadataRevision: base.metadataRevision, metadata: metadata, sourceKind: base.sourceKind, variant: base.variant)
    }

    func testSearchUsesCurrentRowsWithoutRematchingProgressSortOrMenu() async throws {
        let a = try item(1, artist: "river"), b = try item(2, artist: "river"), c = try item(3)
        let reader = D08Reader(snapshot([a, b, c]))
        let model = DownloadLibraryViewModel(repository: reader, controls: D08Controls(),
            sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
        await model.refresh()
        let key = try TagTranslationKey(namespace: "artist", original: "river")
        var lookups = 0
        func query() -> DownloadListQuery { model.query("  artist:川  ", translations: .ready("v1")) }
        let first = query()
        await model.search(first) { keys in
            lookups += 1
            XCTAssertTrue(keys.contains(key))
            return [key: "川"]
        }
        XCTAssertEqual(model.results(for: first).ids, [a.jobID, b.jobID])
        let newA = try changing(a, progress: 1)
        await reader.configure(snapshot([b, c, newA]))
        await model.refresh()
        XCTAssertEqual(query(), first)
        for _ in 0..<5 {
            await model.search(query()) { _ in XCTFail("Repeated lookup"); return [:] }
            XCTAssertEqual(model.results(for: query()).items, [b, newA])
            XCTAssertEqual(model.results(for: query()).status, .ready)
        }
        let other = model.query("river", translations: .ready("v1"))
        await model.search(other) { _ in XCTFail("Names belong to the catalog, not the query"); return [:] }
        XCTAssertEqual(model.results(for: other).ids, [a.jobID, b.jobID])
        await reader.configure(snapshot([b, c, try changing(a, artist: "changed")]))
        await model.refresh()
        XCTAssertNotEqual(query(), first)
        XCTAssertEqual(model.results(for: first).status, .loading)
        await model.search(query()) { _ in lookups += 1; return [key: "川"] }
        XCTAssertEqual(lookups, 2)
        XCTAssertEqual(model.results(for: query()).ids, [b.jobID])
        let updated = model.query("川", translations: .ready("v2"))
        await model.search(updated) { _ in [:] }
        XCTAssertTrue(model.results(for: updated).ids.isEmpty)
    }

    func testOnlyRequiredInputsBlockActionsAndMissingTranslationsKeepKnownRows() async throws {
        let book = try item(20, artist: "river")
        let model = DownloadLibraryViewModel(repository: D08Reader(snapshot([book])), controls: D08Controls(),
            sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
        await model.refresh()
        let empty = model.query("", translations: .failed, reading: .failed)
        XCTAssertEqual(model.results(for: empty).items, [book])
        var filter = DownloadFilters()
        filter.hasRecord = false
        for (query, expected) in [
            (model.query("", filters: filter), DownloadListResults.Status.loading),
            (model.query("", filters: filter, reading: .failed), .readingFailed),
            (model.query("", rules: .loading), .loading), (model.query("", rules: .failed), .rulesFailed),
            (model.query("river", translations: .loading), .loading),
            (model.query("river", translations: .failed), .translationFailed)
        ] {
            await model.search(query) { _ in XCTFail(); return [:] }
            XCTAssertEqual(model.results(for: query).status, expected)
            model.setSelection([book.jobID])
            XCTAssertNil(model.confirmDeletion(in: query))
        }
        let unread = model.query("", filters: filter, translations: .loading, reading: .ready([]))
        await model.search(unread) { _ in XCTFail(); return [:] }
        XCTAssertEqual(model.results(for: unread).items, [book])
        let read = model.query("", filters: filter, reading: .ready([book.summary.reference.key.galleryID]))
        await model.search(read) { _ in XCTFail(); return [:] }
        XCTAssertTrue(model.results(for: read).ready)
        XCTAssertTrue(model.results(for: read).ids.isEmpty)
        let plain = model.query("river", translations: .ready(nil))
        await model.search(plain) { _ in XCTFail(); return [:] }
        XCTAssertTrue(model.results(for: plain).ready)
        let word = model.query("river", translations: .ready("v1"))
        await model.search(word) { _ in throw AppError.storageFull }
        XCTAssertEqual(model.results(for: word).items, [book])
        XCTAssertEqual(model.results(for: word).status, .translationFailed)
        await model.search(word, retry: true) { _ in [:] }
        XCTAssertEqual(model.results(for: word).status, .ready)
        let hidden = try LocalDisplayRule(account: scope.storage.accountID, kind: .category, value: "blocked")
        let none = model.query("absent", rules: .ready([hidden]))
        await model.search(none) { _ in [:] }
        XCTAssertFalse(model.results(for: none).allHidden)
    }

    func testLateDownloadLookupCannotRestoreClearedChangedOrForeignResults() async throws {
        for action in 0..<5 {
            let a = try item(1, artist: "river"), b = try item(2)
            let reader = D08Reader(snapshot([a, b]))
            let model = DownloadLibraryViewModel(repository: reader, controls: D08Controls(),
                sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
            await model.refresh()
            let old = model.query("river", translations: .ready("old"))
            let gate = D08Tick()
            let pending = Task {
                await model.search(old) { _ in try? await gate.wait(); return [:] }
            }
            while !(await gate.waiting()) { await Task.yield() }
            let current = model.query(action == 1 ? "" : "gallery")
            switch action {
            case 0, 1: await model.search(current) { _ in [:] }
            case 2: pending.cancel()
            case 3: model.setScope(try scope.advanced())
            default:
                await reader.configure(snapshot([b], target: .unfiled))
                await model.selectTarget(.unfiled)
            }
            await gate.release()
            await pending.value
            XCTAssertFalse(model.results(for: old).ready)
            if action < 2 { XCTAssertEqual(model.results(for: current).items, [a, b]) }
            if action == 3 { XCTAssertTrue(model.items.isEmpty) }
        }
    }

    func testDeleteNeedsExactlyTheConfirmedSelectionAndMembership() async throws {
        let items = try (1...4).map { try item($0) }
        for operation in 0...8 {
            let reader = D08Reader(snapshot(items)), controls = D08Controls()
            let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let model = DownloadLibraryViewModel(repository: reader, controls: controls, sessions: sessions, scope: scope)
            await model.refresh()
            let chosen = Set(items.prefix(2).map(\.jobID))
            model.setSelection(chosen)
            let confirmation = try XCTUnwrap(model.confirmDeletion(in: model.query("")))
            switch operation {
            case 0: model.setSelection([items[1].jobID])
            case 1: model.setSelection(Set(items.suffix(2).map(\.jobID)))
            case 2:
                await reader.configure(snapshot([try changing(items[0], membership: 2)] + items.dropFirst()))
                await model.refresh()
            case 3, 4: break
            case 5: await sessions.update(.init(scope: try scope.advanced(), authentication: .authenticated))
            case 7:
                // The folder move is committed, but the next poll has not reached the view yet.
                await reader.configure(snapshot([try changing(items[0], membership: 2)] + items.dropFirst()))
            case 8: await reader.configure(failed: true)
            default:
                await reader.configure(snapshot((try [changing(items[0], progress: 1)] + items.dropFirst()).reversed()))
                await model.refresh()
            }
            let failures = await model.deleteSelected(confirmation) {
                operation == 4 ? nil : model.query(operation == 3 ? "other" : "")
            }
            let sent = await controls.calls
            if operation == 6 {
                XCTAssertEqual(failures, 0)
                XCTAssertEqual(Set(sent), chosen)
            } else {
                XCTAssertNil(failures)
                XCTAssertTrue(sent.isEmpty)
            }
        }
    }

    func testVisibleBatchSharesQueryAndStopsWhenScopeChanges() async throws {
        let values = try (1...10).map { n -> DownloadLibraryItem in
            let base = try item(n, artist: n <= 3 ? "river" : "other")
            let summary = try GallerySummary(reference: base.summary.reference, title: "book \(n)",
                category: n == 3 ? "hidden" : "other", pageCount: base.totalPages)
            return try DownloadLibraryItem(jobID: base.jobID, owner: base.owner, folderID: nil, summary: summary,
                state: base.state, completedPages: base.completedPages, totalPages: base.totalPages,
                addedAt: base.addedAt, firstCompletedAt: nil, completionTimePolicy: base.completionTimePolicy,
                completionTimeOrigin: .unknown, membershipRevision: base.membershipRevision,
                metadataRevision: base.metadataRevision, metadata: base.metadata)
        }
        let rule = try LocalDisplayRule(account: scope.storage.accountID, kind: .category, value: "hidden")
        for mode in 0...2 {
            let reader = D08Reader(snapshot(values))
            let controls = BatchStub(values.map { .init(id: $0.jobID, storage: scope.storage, generation: 1,
                state: .queued, source: .pages, actions: [.pause]) })
            let model = DownloadLibraryViewModel(repository: reader, controls: controls,
                sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
            await model.refresh()
            let query = model.query("river", translations: .ready("v1"), rules: .ready([rule]))
            var reads = 0
            await model.search(query) { _ in reads += 1; return [:] }
            let initial = model.results(for: query)
            XCTAssertEqual(initial.items, Array(values.prefix(2)))
            XCTAssertEqual(initial.ids.count, 2)
            XCTAssertEqual(model.count(.pause, in: initial.items, selected: false), 2)
            model.setSelection([values[0].jobID])
            let search = model.searchTicket
            await controls.configure(hold: mode == 2)
            let batch = Task {
                await model.runBatch(.pause, items: initial.items, selected: mode == 1) {
                    model.results(for: query).ready
                }
            }
            if mode == 2 {
                while await controls.calls.isEmpty { await Task.yield() }
                let narrowed = model.query("book 3", rules: .ready([rule]))
                await model.search(narrowed) { _ in XCTFail(); return [:] }
                XCTAssertTrue(model.results(for: narrowed).allHidden)
                await controls.unblock()
            }
            await batch.value
            let sent = await controls.calls
            XCTAssertEqual(sent, values.prefix(mode == 0 ? 2 : 1).map(\.jobID))
            XCTAssertEqual(reads, 1)
            if mode != 2 { XCTAssertEqual(model.searchTicket, search) }
        }
    }

    func testReadingFiltersRespectIdentityAndMissingRecords() throws {
        let base = try item(4, artist: "river")
        let copy = try DownloadLibraryItem(jobID: UUID(), owner: base.owner, folderID: nil, summary: base.summary,
            state: .paused, completedPages: NonnegativeCount(0), totalPages: base.totalPages, addedAt: nil,
            firstCompletedAt: nil, completionTimePolicy: .recordFirstObserved, completionTimeOrigin: .unknown,
            membershipRevision: base.membershipRevision, metadataRevision: base.metadataRevision, metadata: base.metadata,
            sourceKind: .archive, variant: .original)
        var filter = DownloadFilters()
        let key = try TagTranslationKey(namespace: "artist", original: "river")
        let values = [base, copy]
        XCTAssertTrue(filter.includes(base, read: nil, query: "RIVER", names: [:]))
        XCTAssertFalse(filter.includes(base, read: nil, query: "江", names: [:]))
        filter.source = .archive; filter.variant = .original; filter.hasRecord = true
        XCTAssertEqual(values.filter { filter.includes($0, read: true, query: "artist:江", names: [key: "江"]) }.map(\.jobID), [copy.jobID])
        filter.hasRecord = false
        XCTAssertFalse(filter.includes(copy, read: nil, query: "", names: [:]))
        XCTAssertTrue(filter.includes(copy, read: false, query: "gallery", names: [:]))
        XCTAssertFalse(filter.includes(copy, read: true, query: "", names: [:]))
    }

    func testBatchStateRulesAndUnknownProtection() throws {
        let online = SessionState(scope: scope, authentication: .authenticated)
        for state in [DownloadJobState.queued, .resolving, .downloading, .paused, .waitingForNetwork,
                      .authenticationRequired, .failed, .completed, .cancelled] {
            let actions = DownloadBatchCandidate.pageActions(state: state, failures: [.transport(code: -1)], session: online)
            XCTAssertEqual(actions.contains(.pause), [.queued,.resolving,.downloading].contains(state))
            XCTAssertEqual(actions.contains(.resume), [.paused,.waitingForNetwork,.authenticationRequired,.failed,.cancelled].contains(state))
            XCTAssertEqual(actions.contains(.cancel), ![.cancelled,.completed].contains(state))
            XCTAssertTrue(DownloadBatchCandidate.archiveActions(state: state, operation: nil, session: online, running: false).isEmpty)
        }
        for error in [AppError.originalOutcomeUnknown, .quotaExceeded, .accessDenied, .originalUnavailable, .parseMismatch] {
            XCTAssertEqual(DownloadBatchCandidate.pageActions(state: .paused, failures: [error], session: online), [.cancel])
        }
        XCTAssertEqual(DownloadBatchCandidate.pageActions(state: .authenticationRequired, failures: [], session: nil), [.cancel])
    }

    private func mixedBatch() throws -> ([DownloadLibraryItem], [DownloadBatchCandidate]) {
        let states: [(DownloadJobState, DownloadSourceKind, Set<DownloadBatchAction>)] = [
            (.downloading,.pages,[.pause,.cancel]), (.paused,.pages,[.resume,.cancel]),
            (.downloading,.archive,[.pause]), (.paused,.archive,[.resume]), (.completed,.pages,[]),
            (.cancelled,.pages,[.resume]), (.authenticationRequired,.pages,[.cancel]), (.completed,.archive,[])]
        let items = try states.enumerated().map { index, row in
            let base = try item(index + 1)
            let summary = try GallerySummary(reference: base.summary.reference, title: index < 6 ? "orchard" : "elsewhere",
                category: index == 3 ? "hidden" : "other", pageCount: base.totalPages)
            return try DownloadLibraryItem(jobID: base.jobID, owner: base.owner, folderID: nil, summary: summary,
                state: row.0, completedPages: NonnegativeCount(row.0 == .completed ? 1 : 0), totalPages: base.totalPages,
                addedAt: nil, firstCompletedAt: nil, completionTimePolicy: .recordFirstObserved, completionTimeOrigin: .unknown,
                membershipRevision: base.membershipRevision, metadataRevision: base.metadataRevision, metadata: base.metadata,
                sourceKind: row.1)
        }
        let candidates = zip(items,states).map { item, row in
            DownloadBatchCandidate(id: item.jobID, storage: scope.storage, generation: 1, state: row.0, source: row.1, actions: row.2)
        }
        return (items, candidates)
    }

    func testSearchAndRulesConstrainMixedBatchTargets() async throws {
        let (items, candidates) = try mixedBatch()
        let hidden = try LocalDisplayRule(account: scope.storage.accountID, kind: .category, value: "hidden")
        // Before hiding D, Resume All allows B and D. An explicit selection also allows F.
        let cases: [(DownloadBatchAction, Bool, [LocalDisplayRule], [Int])] = [
            (.resume, false, [], [1, 3]), (.resume, true, [], [1, 3, 5]),
            (.pause, true, [], [0, 2]), (.cancel, true, [], [0, 1]),
            (.resume, false, [hidden], [1])
        ]
        for (action, selected, rules, expected) in cases {
            let controls = BatchStub(candidates)
            let model = DownloadLibraryViewModel(repository: D08Reader(snapshot(items)), controls: controls,
                sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
            await model.refresh()
            let query = model.query("orchard", rules: .ready(rules))
            await model.search(query) { _ in XCTFail("No translation dataset"); return [:] }
            let results = model.results(for: query)
            XCTAssertTrue(results.ready)
            XCTAssertEqual(results.ids.count, rules.isEmpty ? 6 : 5)
            if selected { model.setSelection(results.ids) }
            XCTAssertEqual(model.count(action, in: results.items, selected: selected), expected.count)
            await model.runBatch(action, items: results.items, selected: selected) { model.results(for: query).ready }
            let calls = await controls.calls
            XCTAssertEqual(Set(calls), Set(expected.map { items[$0].jobID }))
            XCTAssertEqual(calls.count, expected.count)
        }
    }

    func testBatchUnionExactTargetsAndSelection() async throws {
        let (items, candidates) = try mixedBatch()
        let sets = [[4,7],[3,4],[2,7],[6,4],[2,3],[1,4],[0,2,4],[2,1],[0,1,2,3,4,5]]
        for (mask, indices) in sets.enumerated() {
            for action in DownloadBatchAction.allCases {
                let controls = BatchStub(candidates)
                let reader = D08Reader(snapshot(items))
                let model = DownloadLibraryViewModel(repository: reader, controls: controls,
                    sessions: MutableSessionProvider(.init(scope: scope, authentication: .authenticated)), scope: scope)
                await model.refresh()
                let ids = Set(indices.map { items[$0].jobID })
                model.setSelection(ids)
                let visible = Array(items.reversed()) + [items[0]]
                let expected = Set(indices.filter { candidates[$0].actions.contains(action) }.map { items[$0].jobID })
                if mask < 8 {
                    let flag = action == .resume ? 1 : action == .pause ? 2 : 4
                    XCTAssertEqual(!expected.isEmpty, [0, 1, 2, 4, 3, 5, 6, 7][mask] & flag != 0)
                }
                XCTAssertEqual(model.count(action, in: visible, selected: true), expected.count)
                await model.runBatch(action, items: visible, selected: true) { true }
                let calls = await controls.calls
                XCTAssertEqual(Set(calls), expected)
                XCTAssertEqual(calls.count, expected.count)
                XCTAssertEqual(model.selection, ids)
                if mask == 8 {
                    XCTAssertEqual(model.count(.resume, in: items, selected: false), 2)
                }
            }
        }
    }

    func testBatchPartialFailureAndInvalidation() async throws {
        let items = try (1...5).map { try item($0) }
        for mode in 0...2 {
            let controls = BatchStub(items.map { .init(id: $0.jobID, storage: scope.storage, generation: 1,
                state: .queued, source: .pages, actions: [.pause,.cancel]) })
            await controls.configure(hold: mode != 0, failSecond: true)
            let reader = D08Reader(snapshot(items))
            let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
            let model = DownloadLibraryViewModel(repository: reader, controls: controls, sessions: sessions, scope: scope)
            await model.refresh()
            let visible = Array(items[1...3])
            let task = Task { await model.runBatch(.pause, items: visible, selected: false) { true } }
            if mode != 0 {
                while await controls.calls.isEmpty { await Task.yield() }
                await model.runBatch(.pause, items: items, selected: false) { true }
                if mode == 1 { model.setScope(try scope.advanced()) }
                else { task.cancel() }
                await controls.unblock()
            }
            await task.value
            let calls = await controls.calls, loads = await reader.count()
            XCTAssertEqual(calls, visible.prefix(mode == 0 ? 3 : 1).map { $0.jobID })
            XCTAssertEqual(loads, mode == 0 ? 2 : 1)
            XCTAssertTrue(model.busyIDs.isEmpty)
            if mode == 0 {
                XCTAssertEqual(model.batchResult, DownloadBatchResult(succeeded: 1, skipped: 1, failed: 1))
            } else { XCTAssertNil(model.batchResult) }
        }
    }

    func testSearchFindsBothArchiveTitlesAfterLocalTitleFill() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try SQLiteDatabase(url: directory.appendingPathComponent("library.sqlite"))
        let account = scope.storage.accountID
        let folder = try await database.createFolder(name: DownloadFolderName("Archive folder"), account: account)

        let archiveScope = StorageScope(accountID: account, site: .ex)
        let archiveReference = try GalleryReference(key: GalleryKey(site: .ex, galleryID: GalleryID(201)),
                                                   token: SensitiveText("synthetic"))
        let archive = try GallerySummary(reference: archiveReference, title: "Saved archive name", pageCount: NonnegativeCount(1))
        let ordinary = try item(202).summary.withSourceTitles(GallerySourceTitles(gn: "Ordinary original", gj: "逐頁見本"))
        let fixture: [(GallerySummary, StorageScope, DownloadSourceKind, DownloadFolderID?)] = [
            (archive, archiveScope, .archive, folder.id), (ordinary, scope.storage, .pages, nil)
        ]
        var ids: [UUID] = []
        for (summary, storage, kind, destination) in fixture {
            let job = try DownloadJob(id: UUID(), scope: storage, reference: summary.reference, state: .queued,
                totalPages: NonnegativeCount(1), completedPages: NonnegativeCount(0), generation: 1, sourceKind: kind)
            let page = try DownloadPage(jobID: job.id, index: PageIndex(0), state: .pending)
            _ = try await database.insertDownloadWithLibrary(summary: summary, snapshot: DownloadSnapshot(job: job, pages: [page]),
                                                             destinationFolderID: destination)
            ids.append(job.id)
        }
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated, permitsNetwork: false))
        let model = DownloadLibraryViewModel(repository: DownloadLibraryRepository(database: database, sessions: sessions),
                                             controls: D08Controls(), sessions: sessions, scope: scope)
        await model.refresh()
        func matches(_ word: String) async -> [DownloadLibraryItem] {
            let query = model.query(word)
            await model.search(query) { _ in [:] }
            let result = model.results(for: query)
            XCTAssertTrue(result.ready)
            return result.items
        }
        let all = await matches("")
        let saved = await matches("saved archive")
        let pages = await matches("逐頁")
        let missing = await matches("アーカイブ")
        XCTAssertEqual(all.count, 2)
        XCTAssertEqual(saved.map(\.jobID), [ids[0]])
        XCTAssertEqual(pages.map(\.jobID), [ids[1]])
        XCTAssertTrue(missing.isEmpty)

        try await database.fillGallerySourceTitles(GallerySourceTitles(gn: "Canonical original", gj: "アーカイブ見本"),
                                                   reference: archiveReference, scope: archiveScope)
        await model.refresh()
        let filled = await matches("アーカイブ")
        let originals = await matches("ORIGINAL")
        XCTAssertEqual(filled.map(\.jobID), [ids[0]])
        XCTAssertEqual(originals.count, 2)

        await model.selectTarget(.unfiled)
        let unfiled = await matches("アーカイブ")
        XCTAssertTrue(unfiled.isEmpty)
        await model.selectTarget(.folder(folder.id))
        let inFolder = await matches("アーカイブ")
        XCTAssertEqual(inFolder.map(\.sourceKind), [.archive])
        await database.close()
    }

    func testEmptyLibraryBackgroundRefreshDoesNotBecomeInitialLoadingAgain() async throws {
        let reader=D08Reader(snapshot([])), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope)
        XCTAssertFalse(model.hasLoaded)
        await model.refresh(); XCTAssertTrue(model.hasLoaded)
        await reader.configure(held:true)
        let refresh=Task { await model.refresh() }
        while !(await reader.waiting()) { await Task.yield() }
        XCTAssertFalse(model.loading); XCTAssertTrue(model.hasLoaded)
        await reader.release(); await refresh.value
        let next=SessionScope(storage:scope.storage,generation:scope.generation + 1)
        model.setScope(next); XCTAssertFalse(model.hasLoaded)
    }
    func testUnchangedPollingDoesNotInvalidateListButChangedCountsDo() async throws {
        let a=try item(1), reader=D08Reader(snapshot([try item(1)]))
        let sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope)
        await model.refresh()
        let changes=D09ObservationCounter()
        withObservationTracking {
            _ = model.folders; _ = model.counts; _ = model.items
            _ = model.loading; _ = model.hasLoaded; _ = model.error
        } onChange: { changes.increment() }
        await model.refresh(); await model.refresh()
        XCTAssertEqual(changes.count(),0)
        await reader.configure(snapshot([a,try item(2)]))
        await model.refresh()
        XCTAssertGreaterThan(changes.count(),0)
        XCTAssertEqual(model.counts[.all],2)
        XCTAssertEqual(model.items.count,2)
    }
    func testPollingOnlyInvalidatesSelectionWhenSelectedIDsChange() async throws {
        let item = try item(1)
        let reader = D08Reader(snapshot([item]))
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = DownloadLibraryViewModel(repository: reader, controls: D08Controls(), sessions: sessions, scope: scope)
        await model.refresh()
        model.setSelection([item.jobID])

        let changes = D09ObservationCounter()
        withObservationTracking {
            _ = model.selection
        } onChange: { changes.increment() }

        await model.refresh()
        XCTAssertEqual(changes.count(), 0)
        let updated = try self.item(1, artist: "Updated metadata")
        await reader.configure(snapshot([updated]))
        await model.refresh()
        XCTAssertEqual(model.items, [updated])
        XCTAssertEqual(model.selection, [item.jobID])
        XCTAssertEqual(changes.count(), 0)

        await reader.configure(snapshot([]))
        await model.refresh()
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(changes.count(), 1)
    }

    func testLateOldTargetCannotReplaceNewTarget() async throws {
        let a=try item(1), b=try item(2)
        let reader=D08Reader(snapshot([a])), controls=D08Controls(), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:controls,sessions:sessions,scope:scope)
        await reader.configure(held:true)
        let old=Task { await model.refresh() }
        while !(await reader.waiting()) { await Task.yield() }
        await reader.configure(snapshot([b],target:.unfiled))
        await model.selectTarget(.unfiled)
        await reader.release(); await old.value
        XCTAssertEqual(model.target,.unfiled); XCTAssertEqual(model.items.map(\.jobID),[b.jobID]); XCTAssertFalse(model.loading)
    }
    func testSelectionAnchorIntersectionAndErrorsPreserveContent() async throws {
        let a=try item(1),b=try item(2)
        let reader=D08Reader(snapshot([a,b])), controls=D08Controls(), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:controls,sessions:sessions,scope:scope)
        await model.refresh(); model.setSelection([a.jobID,b.jobID,UUID()]); model.setVisibleAnchor(b.jobID)
        await reader.configure(snapshot([b])); await model.refresh()
        XCTAssertEqual(model.selection,[b.jobID]); XCTAssertEqual(model.visibleAnchor,b.jobID)
        await reader.configure(failed:true); await model.refresh(force:true)
        XCTAssertEqual(model.items,[b]); XCTAssertEqual(model.error,.unavailable)
        await reader.configure(snapshot([])); await model.refresh()
        XCTAssertTrue(model.items.isEmpty); XCTAssertTrue(model.selection.isEmpty); XCTAssertNil(model.visibleAnchor); XCTAssertNil(model.error)
    }
    func testScopeChangeAndLateResponseClearOldAccountData() async throws {
        let reader=D08Reader(snapshot([try item(1)])), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope)
        await model.refresh(); await reader.configure(held:true)
        let old=Task { await model.refresh() }; while !(await reader.waiting()) { await Task.yield() }
        let next=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.ex),generation:2)
        await sessions.update(SessionState(scope:next,authentication:.authenticated)); model.setScope(next)
        await reader.release(); await old.value
        XCTAssertTrue(model.items.isEmpty); XCTAssertTrue(model.selection.isEmpty); XCTAssertFalse(model.loading)
        // A model whose caller has not yet delivered the scope update also rejects stale data.
        model.setScope(scope); await model.refresh(); XCTAssertEqual(model.error,.staleSession); XCTAssertTrue(model.items.isEmpty)
    }
    func testDisplaySortNeverControlsSchedulerAndBusyRequestsAreCoalesced() async throws {
        let a=try item(1,artist:"Z"),b=try item(2,artist:"A")
        let reader=D08Reader(snapshot([a,b])), controls=D08Controls(), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:controls,sessions:sessions,scope:scope)
        await model.refresh(); model.setSelection([a.jobID]); model.setVisibleAnchor(a.jobID)
        await model.setSort(DownloadSort(field:.artist))
        XCTAssertEqual(model.items.map(\.jobID),[b.jobID,a.jobID]); XCTAssertEqual(model.selection,[a.jobID]); XCTAssertEqual(model.visibleAnchor,a.jobID)
        let zero=await controls.count(); XCTAssertEqual(zero,0)
        await controls.configureHeld()
        let action=Task { await model.operate(.pause,id:a.jobID) }
        while !(await controls.waiting()) { await Task.yield() }
        let count=await reader.count(); await model.refresh(); await model.operate(.pause,id:a.jobID)
        let during=await reader.count(); XCTAssertEqual(count,during); XCTAssertEqual(model.busyIDs,[a.jobID])
        await controls.release(); await action.value
        let calls=await controls.count(); XCTAssertEqual(calls,1); XCTAssertTrue(model.busyIDs.isEmpty)
    }
    func testBatchDeleteReservesConfirmedJobsAndRefreshesOnceAfterPartialFailure() async throws {
        let failed = try item(1), deleted = try item(2), untouched = try item(3)
        let reader = D08Reader(snapshot([failed, deleted, untouched]))
        let controls = D08Controls()
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = DownloadLibraryViewModel(repository: reader, controls: controls, sessions: sessions, scope: scope)
        await model.refresh()
        model.setSelection([failed.jobID, deleted.jobID])
        await controls.fail(failed.jobID)
        await controls.configureHeld()

        let confirmation = try XCTUnwrap(model.confirmDeletion(in: model.query("")))
        let batch = Task { await model.deleteSelected(confirmation) { model.query("") } }
        while !(await controls.waiting()) { await Task.yield() }
        XCTAssertEqual(model.busyIDs, [failed.jobID, deleted.jobID])
        await model.operate(.pause, id: deleted.jobID)
        await model.refresh()
        let loadsDuringDelete = await reader.count()
        XCTAssertEqual(loadsDuringDelete, 2) // Initial load and preflight, no polling during deletion.

        await reader.configure(snapshot([failed, untouched]))
        await controls.release()
        let remaining = await batch.value
        let calls = await controls.calls
        let loads = await reader.count()
        XCTAssertEqual(remaining, 1)
        XCTAssertEqual(calls, [failed.jobID, deleted.jobID])
        XCTAssertEqual(loads, 3)
        XCTAssertEqual(model.items, [failed, untouched])
        XCTAssertEqual(model.selection, [failed.jobID])
        XCTAssertTrue(model.busyIDs.isEmpty)
    }

    func testBatchDeleteStopsBeforeNextJobWhenSessionChanges() async throws {
        let first = try item(1), second = try item(2)
        let reader = D08Reader(snapshot([first, second]))
        let controls = D08Controls()
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = DownloadLibraryViewModel(repository: reader, controls: controls, sessions: sessions, scope: scope)
        await model.refresh()
        await controls.configureHeld()
        model.setSelection([first.jobID, second.jobID])
        let confirmation = try XCTUnwrap(model.confirmDeletion(in: model.query("")))
        let batch = Task { await model.deleteSelected(confirmation) { model.query("") } }
        while !(await controls.waiting()) { await Task.yield() }
        let next = SessionScope(storage: scope.storage, generation: scope.generation + 1)
        await sessions.update(SessionState(scope: next, authentication: .authenticated))
        await controls.release()
        _ = await batch.value
        let calls = await controls.calls
        XCTAssertEqual(calls, [first.jobID])
        XCTAssertEqual(model.error, .staleSession)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.busyIDs.isEmpty)
    }

    func testPollingOnlyVisibleForegroundAndLateHiddenLoadIsIgnored() async throws {
        let a=try item(1), reader=D08Reader(snapshot([])), tick=D08Tick(), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope,waitForPoll:{ try await tick.wait() })
        model.setActivity(visible:true,foreground:false)
        let initial=await reader.count(); XCTAssertEqual(initial,0)
        model.setActivity(visible:true,foreground:true)
        while !(await tick.waiting()) { await Task.yield() }
        model.setActivity(visible:false,foreground:true); await tick.release()
        XCTAssertFalse(model.polling)
        await reader.configure(snapshot([a]),held:true)
        model.setActivity(visible:true,foreground:true)
        while !(await reader.waiting()) { await Task.yield() }
        model.setActivity(visible:true,foreground:false); await reader.release()
        // Queue an actor read after release; cancelled refresh must not publish captured contents.
        _ = await reader.count()
        XCTAssertTrue(model.items.isEmpty); XCTAssertFalse(model.loading)
        // Release any injected sleep reached by the exiting loop.
        await tick.release()
    }
    func testResumingFolderPollingAfterReadbackWaitsForTheNextTick() async throws {
        let reader = D08Reader(snapshot([])), tick = D08Tick()
        let sessions = MutableSessionProvider(SessionState(scope: scope, authentication: .authenticated))
        let model = DownloadLibraryViewModel(repository: reader, controls: D08Controls(), sessions: sessions,
                                             scope: scope, waitForPoll: { try await tick.wait() })
        await model.refresh(force: true)
        model.setActivity(visible: true, foreground: true, refreshImmediately: false)
        while !(await tick.waiting()) { await Task.yield() }
        let beforeTick = await reader.count()
        XCTAssertEqual(beforeTick, 1)

        await tick.release()
        while !(await tick.waiting()) { await Task.yield() }
        let afterTick = await reader.count()
        XCTAssertEqual(afterTick, 2)

        model.setActivity(visible: false, foreground: true)
        await tick.release()
        XCTAssertFalse(model.polling)
    }

    func testSortSaveFailurePreservesDisplayedSortAndReportsError() async throws {
        let a=try item(1), reader=D08Reader(snapshot([])), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        await reader.configure(snapshot([a]))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope)
        await model.refresh(); await reader.configure(failed:true)
        await model.setSort(DownloadSort(field:.artist))
        XCTAssertEqual(model.sort,DownloadSort()); XCTAssertEqual(model.items,[a]); XCTAssertEqual(model.error,.unavailable)
        await reader.configure(); await model.setSort(DownloadSort(field:.group))
        XCTAssertEqual(model.sort.field,.group); XCTAssertNil(model.error)
    }

    func testDeletedTargetFallbackClearsSelectionAndAnchor() async throws {
        let a=try item(1), folder=DownloadFolderID(UUID())
        let reader=D08Reader(snapshot([a],target:.folder(folder))), sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
        let model=DownloadLibraryViewModel(repository:reader,controls:D08Controls(),sessions:sessions,scope:scope)
        await model.selectTarget(.folder(folder)); model.setSelection([a.jobID]); model.setVisibleAnchor(a.jobID)
        await reader.configure(snapshot([a],target:.unfiled)); await model.refresh()
        XCTAssertEqual(model.target,.unfiled); XCTAssertTrue(model.selection.isEmpty); XCTAssertNil(model.visibleAnchor)
    }
}

@MainActor final class DownloadLibraryRepositoryTests: XCTestCase {
    var directory:URL!
    var url:URL { directory.appendingPathComponent("db") }
    var db:SQLiteDatabase!
    var sessions:MutableSessionProvider!
    let scope=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.eh),generation:1)
    override func setUp() async throws {
        directory=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        db=try SQLiteDatabase(url:url,libraryNow:{DownloadLibraryTimestamp(10)})
        sessions=MutableSessionProvider(SessionState(scope:scope,authentication:.authenticated))
    }
    override func tearDown() async throws { await db.close(); try FileManager.default.removeItem(at:directory) }
    func seed() async throws -> UUID {
        let id=UUID(), ref=try GalleryReference(key:GalleryKey(site:.eh,galleryID:GalleryID(1)),token:SensitiveText("synthetic"))
        let summary=try GallerySummary(reference:ref,title:"title",pageCount:NonnegativeCount(1))
        let job=try DownloadJob(id:id,scope:scope.storage,reference:ref,state:.queued,totalPages:NonnegativeCount(1),completedPages:NonnegativeCount(0),generation:1)
        let snapshot=try DownloadSnapshot(job:job,pages:[DownloadPage(jobID:id,index:PageIndex(0),state:.pending)])
        _ = try await db.insertDownloadWithLibrary(summary:summary,snapshot:snapshot,metadata:DownloadLibraryMetadata.from(detail:GalleryDetail(summary:summary,tags:[.init(namespace:"artist",tags:["A"])]),fetchedAt:DownloadLibraryTimestamp(1)))
        return id
    }
    func testDeletionChecksCommittedFolderMoveBeforeNextPoll() async throws {
        let id = try await seed(), controls = D08Controls()
        let account = scope.storage.accountID
        let folder = try await db.createFolder(name: DownloadFolderName("folder"), account: account)
        let model = DownloadLibraryViewModel(repository: DownloadLibraryRepository(database: db, sessions: sessions),
                                             controls: controls, sessions: sessions, scope: scope)
        await model.refresh()
        let query = model.query("title")
        await model.search(query) { _ in [:] }
        model.setSelection([id])
        let request = try XCTUnwrap(model.confirmDeletion(in: query))
        try await db.moveItems(expectedMembershipRevisions: [id: DownloadLibraryRevision(1)],
                               destinationFolderID: folder.id, account: account)
        let result = await model.deleteSelected(request) { model.query("title") }
        let calls = await controls.count()
        XCTAssertNil(result)
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(model.items.first?.folderID, folder.id)
    }

    func testFolderOverviewCountsMembershipWithoutReadingTaskPayloads() async throws {
        let id=try await seed(), reader=DownloadFolderOverviewReader(database:db,sessions:sessions)
        let folder=try await db.createFolder(name:DownloadFolderName("folder"),account:scope.storage.accountID)
        let first=try await reader.load(target:.all,scope:scope,force:true)
        XCTAssertEqual(first.counts[.all],1); XCTAssertEqual(first.counts[.unfiled],1)
        XCTAssertEqual(first.counts[.folder(folder.id)],0); XCTAssertTrue(first.items.isEmpty)
        try await db.moveItems(expectedMembershipRevisions:[id:DownloadLibraryRevision(1)],destinationFolderID:folder.id,account:scope.storage.accountID)
        let raw=try SQLiteConnection(path:url.path)
        try raw.execute("UPDATE download_jobs SET payload=X'00'")
        try raw.execute("UPDATE download_pages SET payload=X'00'")
        try raw.execute("UPDATE galleries SET payload=X'00'")
        try raw.execute("UPDATE download_library_items SET artistsPayload=X'00'")
        raw.close()
        let moved=try await reader.load(target:.all,scope:scope,force:false)
        XCTAssertEqual(moved.counts[.unfiled],0); XCTAssertEqual(moved.counts[.folder(folder.id)],1)
        XCTAssertEqual(moved.folders,[folder]); XCTAssertTrue(moved.items.isEmpty)
        try await db.deleteFolderAndUnfile(id:folder.id,expectedRevision:folder.revision,account:scope.storage.accountID)
        let deleted=try await reader.load(target:.all,scope:scope,force:false)
        XCTAssertEqual(deleted.counts[.all],1); XCTAssertEqual(deleted.counts[.unfiled],1); XCTAssertTrue(deleted.folders.isEmpty)
        let other=SessionScope(storage:StorageScope(accountID:AccountID(UUID()),site:.ex),generation:2)
        await sessions.update(SessionState(scope:other,authentication:.authenticated))
        do { _ = try await reader.load(target:.all,scope:scope,force:false); XCTFail() } catch { XCTAssertEqual(error as? AppError,.staleSession) }
        let isolated=try await reader.load(target:.all,scope:other,force:false)
        XCTAssertEqual(isolated.counts[.all],0); XCTAssertTrue(isolated.folders.isEmpty)
    }
    func testScalarProgressPollingDoesNotDecodeAnyPayloadAndForceReportsCorruption() async throws {
        let id=try await seed(), repository=DownloadLibraryRepository(database:db,sessions:sessions)
        let first=try await repository.load(target:.all,scope:scope)
        let raw=try SQLiteConnection(path:url.path)
        try raw.execute("UPDATE download_jobs SET state='paused',payload=X'00'")
        try raw.execute("UPDATE download_pages SET payload=X'00'")
        try raw.execute("UPDATE galleries SET payload=X'00'")
        try raw.execute("UPDATE download_library_items SET artistsPayload=X'00'")
        raw.close()
        let polled=try await repository.load(target:.all,scope:scope)
        XCTAssertEqual(polled.items[0].jobID,id); XCTAssertEqual(polled.items[0].state,.paused); XCTAssertEqual(polled.items[0].summary,first.items[0].summary)
        do { _ = try await repository.load(target:.all,scope:scope,force:true); XCTFail() } catch { XCTAssertEqual(error as? PersistenceError,.corruptRecord) }
    }
    func testFolderMetadataDirtyCountsAndDeletedTargetFallback() async throws {
        let id=try await seed(), repository=DownloadLibraryRepository(database:db,sessions:sessions)
        _ = try await repository.load(target:.all,scope:scope)
        let f=try await db.createFolder(name:DownloadFolderName("folder"),account:scope.storage.accountID)
        try await db.moveItems(expectedMembershipRevisions:[id:DownloadLibraryRevision(1)],destinationFolderID:f.id,account:scope.storage.accountID)
        try await db.renameFolder(id:f.id,name:DownloadFolderName("renamed"),expectedRevision:f.revision,account:scope.storage.accountID)
        let metadata=try DownloadLibraryMetadata(artists:["new"],groups:[],state:.complete,sourceSite:.ex,fetchedAt:DownloadLibraryTimestamp(20))
        try await db.updateMetadata(jobID:id,metadata:metadata,expectedMetadataRevision:DownloadLibraryRevision(1),account:scope.storage.accountID)
        let dirty=try await repository.load(target:.folder(f.id),scope:scope)
        XCTAssertEqual(dirty.items[0].metadata,metadata); XCTAssertEqual(dirty.folders[0].displayName.value,"renamed"); XCTAssertEqual(dirty.counts[.all],1); XCTAssertEqual(dirty.counts[.unfiled],0)
        try await db.deleteFolderAndUnfile(id:f.id,expectedRevision:DownloadLibraryRevision(2),account:scope.storage.accountID)
        let fallback=try await repository.load(target:.folder(f.id),scope:scope)
        XCTAssertEqual(fallback.target,.unfiled); XCTAssertEqual(fallback.items[0].jobID,id); XCTAssertEqual(fallback.counts[.unfiled],1)
    }
    func testSortPersistenceAndScopeRevalidation() async throws {
        _ = try await seed(); let repository=DownloadLibraryRepository(database:db,sessions:sessions)
        try await repository.saveSort(DownloadSort(field:.group,direction:.descending),target:.all,scope:scope)
        let restored=try await DownloadLibraryRepository(database:db,sessions:sessions).load(target:.all,scope:scope)
        XCTAssertEqual(restored.sort,DownloadSort(field:.group,direction:.descending))
        await sessions.update(SessionState(scope:SessionScope(storage:scope.storage,generation:2),authentication:.authenticated))
        do { _ = try await repository.load(target:.all,scope:scope); XCTFail() } catch { XCTAssertEqual(error as? AppError,.staleSession) }
    }
}