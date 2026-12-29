import Foundation
import XCTest
import ErosCore
@testable import ErosServices

@MainActor final class DownloadConversionBatchTests: XCTestCase {
    private let scope = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .eh), generation: 1)
    private var key: String { "download.convert.\(scope.storage.accountID.value.uuidString).all" }
    private let ready = DownloadConversionPreview(packed: false, pending: nil, requiredSpace: 10, busy: false)
    private let busy = DownloadConversionPreview(packed: false, pending: nil, requiredSpace: 10, busy: true)
    private let packed = DownloadConversionPreview(packed: true, pending: nil, requiredSpace: 10, busy: false)

    private func batch(_ defaults: UserDefaults) -> DownloadConversionBatch {
        DownloadConversionBatch(scope: scope, target: .all, item: nil, defaults: defaults)
    }
    private func book(_ n: Int) throws -> DownloadLibraryItem {
        let ref = try GalleryReference(key: GalleryKey(site: .eh, galleryID: GalleryID(Int64(n))),
                                       token: SensitiveText("synthetic"))
        return try DownloadLibraryItem(jobID: UUID(), owner: scope.storage.accountID, folderID: nil,
            summary: GallerySummary(reference: ref, title: "Synthetic"), state: .completed,
            completedPages: NonnegativeCount(1), totalPages: NonnegativeCount(1), addedAt: nil, firstCompletedAt: nil,
            completionTimePolicy: .recordFirstObserved, completionTimeOrigin: .unknown,
            membershipRevision: DownloadLibraryRevision(1), metadataRevision: DownloadLibraryRevision(1), metadata: .unknown)
    }
    private func legacy(_ books: [DownloadLibraryItem], next: Int, defaults: UserDefaults) throws {
        let data = try JSONSerialization.data(withJSONObject: ["jobs": books.map { $0.jobID.uuidString }, "packing": true])
        defaults.set(data, forKey: key)
        defaults.set(next, forKey: key + ".next")
    }

    func testLegacyOrderAndTransientPreviewFailuresSurviveResume() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = try (1...5).map(book)
        let all = [try book(6)] + original.reversed()
        try legacy(original, next: 1, defaults: defaults)
        let saved = defaults.data(forKey: key)
        let first = batch(defaults)
        await first.load(items: { all }, preview: { _ in throw AppError.storageFull }, check: {})
        XCTAssertTrue(first.needsRecheck)
        XCTAssertTrue(first.eligible.isEmpty)
        XCTAssertEqual(first.pending?.count, 4)
        XCTAssertEqual(defaults.data(forKey: key), saved)
        let second = batch(defaults)
        await second.load(items: { all }, preview: { item in
            if item.jobID == original[1].jobID { return self.busy }
            if item.jobID == original[3].jobID { throw AppError.notFound }
            return self.ready
        }, check: {})
        XCTAssertEqual(second.rows.map(\.id), original.dropFirst().map(\.jobID))
        var processed: [UUID] = []
        await second.run { item, packing in
            XCTAssertTrue(packing)
            processed.append(item.jobID)
        }
        XCTAssertEqual(processed, [original[2].jobID, original[4].jobID])
        XCTAssertEqual(second.pending?.count, 2)
        // Interrupted cleanup of the old cursor must not advance the new record.
        defaults.set(4, forKey: key + ".next")
        let reopened = batch(defaults)
        await reopened.load(items: { all }, preview: { _ in self.ready }, check: {})
        XCTAssertEqual(reopened.eligible.map(\.id), [original[1].jobID, original[3].jobID])
        await reopened.run { item, _ in processed.append(item.jobID) }
        XCTAssertEqual(Set(processed), Set(original.dropFirst().map(\.jobID)))
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertNil(defaults.object(forKey: key + ".next"))
    }

    func testEmptyOrChangedScopeCannotRemoveOldIntentBeforeVerification() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = try (1...3).map(book)
        try legacy(original, next: 0, defaults: defaults)
        let saved = defaults.data(forKey: key)
        let model = batch(defaults)
        var count = 0
        await model.load(items: { [] }, preview: { _ in self.ready }, check: {
            count += 1
            if count == 2 { throw AppError.staleSession }
        })
        XCTAssertEqual(defaults.data(forKey: key), saved)
        XCTAssertTrue(model.needsRecheck)
        await model.load(items: { original }, preview: { _ in throw CancellationError() }, check: {})
        XCTAssertEqual(defaults.data(forKey: key), saved)
        // The first book moved out, the second was already converted, and the third remains.
        await model.load(items: { [original[2], original[1]] }, preview: {
            $0.jobID == original[1].jobID ? self.packed : self.ready
        }, check: {})
        XCTAssertEqual(model.removed, 1)
        XCTAssertEqual(model.eligible.map(\.id), [original[2].jobID])
        await model.run { item, _ in XCTAssertEqual(item.jobID, original[2].jobID) }
        XCTAssertNil(defaults.object(forKey: key))
    }

    func testBusyAndStoppedConversionsKeepDirectionAndRemainingBooks() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = try (1...4).map(book)
        let a = batch(defaults)
        await a.load(items: { original }, preview: { _ in self.packed }, check: {})
        a.packing = false
        await a.run { item, packing in
            XCTAssertFalse(packing)
            if item.jobID == original[0].jobID { throw DownloadConversionIssue.busy }
            if item.jobID == original[2].jobID { throw CancellationError() }
        }
        XCTAssertEqual(a.completed, 1)
        XCTAssertEqual(a.failed, 0)
        let b = batch(defaults)
        await b.load(items: { original }, preview: { _ in self.packed }, check: {})
        XCTAssertFalse(b.packing)
        XCTAssertEqual(b.eligible.map(\.id), [original[0].jobID, original[2].jobID, original[3].jobID])
        let saved = defaults.data(forKey: key)
        let other = SessionScope(storage: StorageScope(accountID: AccountID(UUID()), site: .ex), generation: 2)
        let foreign = DownloadConversionBatch(scope: other, target: .all, item: nil, defaults: defaults)
        await foreign.load(items: { original }, preview: { _ in self.ready }, check: {})
        XCTAssertTrue(foreign.rows.isEmpty)
        XCTAssertEqual(defaults.data(forKey: key), saved)
    }
}
