import Foundation
import Observation
import ErosCore

public enum DownloadLibraryViewError: String, Sendable { case staleSession, conflict, unavailable, primaryHasRetainedCopies }
@MainActor @Observable public final class DownloadLibraryViewModel {
    public private(set) var scope: SessionScope
    public private(set) var target: DownloadLibraryTarget = .all
    public private(set) var sort = DownloadSort()
    public private(set) var items: [DownloadLibraryItem] = []
    private(set) var searchContent = UUID()
    private(set) var itemIDs = Set<UUID>()
    public private(set) var galleryIDs = Set<GalleryID>()
    var filtered: (query: DownloadListQuery, result: DownloadListResults)?
    @ObservationIgnored var searchTicket = UUID()
    @ObservationIgnored var searchNames: (version: String, values: [TagTranslationKey: String])?
    public private(set) var folders: [DownloadFolder] = []
    public private(set) var counts: [DownloadLibraryTarget:Int] = [:]
    public private(set) var selection: Set<UUID> = []
    public private(set) var visibleAnchor: UUID?
    public private(set) var busyIDs: Set<UUID> = []
    public private(set) var loading = false
    public private(set) var hasLoaded = false
    public private(set) var error: DownloadLibraryViewError?
    public private(set) var polling = false
    private let repository: any DownloadLibraryReading
    private let controls: any DownloadLibraryControlling
    private let sessions: any SessionProvider
    private let waitForPoll: @Sendable () async throws -> Void
    private var revision=UUID()
    private var dirty=false
    private var dirtyRevision=UUID()
    public private(set) var sortSaving=false
    private var operations: [UUID:UUID] = [:]
    private var pollTask: Task<Void,Never>?
    private var activity=UUID()
    private var candidates: [UUID: DownloadBatchCandidate] = [:]
    public private(set) var batching = false
    public private(set) var batchResult: DownloadBatchResult?
    public func dismissBatchResult() { batchResult = nil }

    private func batchTargets(_ action: DownloadBatchAction, items: [DownloadLibraryItem],
                              selected: Bool) -> [DownloadBatchCandidate] {
        var seen = Set<UUID>()
        return items.compactMap { item in
            guard item.owner == scope.storage.accountID, let candidate = candidates[item.jobID],
                  candidate.source == item.sourceKind, candidate.state == item.state,
                  candidate.storage.accountID == item.owner, candidate.actions.contains(action),
                  selected || action != .resume || item.state != .cancelled,
                  !selected || selection.contains(item.jobID),
                  seen.insert(item.jobID).inserted else { return nil }
            return candidate
        }
    }

    public func count(_ action: DownloadBatchAction, in items: [DownloadLibraryItem], selected: Bool) -> Int {
        batchTargets(action, items: items, selected: selected).count
    }

    public func runBatch(_ action: DownloadBatchAction, items: [DownloadLibraryItem], selected: Bool,
                         valid: @MainActor () -> Bool) async {
        guard !batching, busyIDs.isEmpty, !sortSaving, hasLoaded, valid(),
              let controller = controls as? any DownloadBatchControlling, selected || action != .cancel else { return }
        let targets = batchTargets(action, items: items, selected: selected)
        guard !targets.isEmpty else { return }
        let operation = UUID(), expectedScope = scope, expectedTarget = target, lease = activity
        let ids = targets.map { $0.id }
        for id in ids { operations[id] = operation }
        batching = true
        batchResult = nil
        busyIDs.formUnion(ids)
        revision = UUID()
        var result = DownloadBatchResult()
        func current() -> Bool {
            !Task.isCancelled && lease == activity && expectedScope == scope &&
                expectedTarget == target && operations[ids[0]] == operation && valid()
        }
        var stale = false
        for candidate in targets {
            do {
                guard current() else { break }
                try await check(expectedScope)
                guard current() else { break }
                let changed = try await controller.apply(action, candidate: candidate, scope: expectedScope)
                if changed { result.succeeded += 1 } else { result.skipped += 1 }
            } catch AppError.staleSession { stale = true; break }
            catch is CancellationError { break }
            catch { result.failed += 1 }
        }
        guard operations[ids[0]] == operation else { return }
        let publish = current()
        for id in ids where operations[id] == operation {
            operations[id] = nil
            busyIDs.remove(id)
        }
        batching = false
        markDirty()
        guard publish else { return }
        if stale { present(AppError.staleSession); return }
        if result.failed + result.skipped > 0 { batchResult = result }
        await refresh(force: true)
    }

    public init(repository: any DownloadLibraryReading, controls: any DownloadLibraryControlling,
                sessions: any SessionProvider, scope: SessionScope, target: DownloadLibraryTarget = .all,
                initialSnapshot: DownloadLibraryViewSnapshot? = nil,
                waitForPoll: @escaping @Sendable () async throws -> Void = { try await Task.sleep(for:.seconds(1)) }) {
        self.repository=repository; self.controls=controls; self.sessions=sessions; self.scope=scope; self.waitForPoll=waitForPoll
        self.target = target
        if let snapshot = initialSnapshot {
            self.target = snapshot.target
            sort = snapshot.sort
            replaceItems(snapshot.items)
            folders = snapshot.folders
            counts = snapshot.counts
            hasLoaded = true
        }
    }

    public func setSelection(_ ids: Set<UUID>) {
        let next = ids.intersection(itemIDs)
        if selection != next { selection = next }
    }

    private func replaceItems(_ next: [DownloadLibraryItem]) {
        let sameContent = Self.sameSearchContent(items, next)
        items = next
        if sameContent {
            if let ids = filtered?.result.ids {
                filtered?.result.items = next.filter { ids.contains($0.jobID) }
            }
        } else {
            itemIDs = Set(next.map(\.jobID))
            galleryIDs = Set(next.map { $0.summary.reference.key.galleryID })
            searchContent = UUID()
            filtered = nil
            searchNames = nil
        }
    }

    private static func sameSearchContent(_ old: [DownloadLibraryItem], _ next: [DownloadLibraryItem]) -> Bool {
        guard old.count == next.count else { return false }
        func same(_ a: DownloadLibraryItem, _ b: DownloadLibraryItem) -> Bool {
            a.summary == b.summary && a.metadata.artists == b.metadata.artists &&
                a.metadata.groups == b.metadata.groups && a.sourceKind == b.sourceKind && a.variant == b.variant
        }
        if zip(old, next).allSatisfy({ $0.jobID == $1.jobID }) {
            return zip(old, next).allSatisfy(same)
        }
        let positions = Dictionary(uniqueKeysWithValues: old.indices.map { (old[$0].jobID, $0) })
        return next.allSatisfy { item in positions[item.jobID].map { same(old[$0], item) } ?? false }
    }
    public func setVisibleAnchor(_ id: UUID?) { visibleAnchor=id.flatMap { id in items.contains { $0.jobID == id } ? id : nil } }
    public func markDirty() { dirty=true; dirtyRevision=UUID() }
    public func setScope(_ scope: SessionScope) {
        guard scope != self.scope else { return }
        setActivity(visible:false,foreground:false)
        revision=UUID(); loading=false; hasLoaded=false
        batching=false; batchResult=nil; candidates=[:]
        self.scope=scope; target = .all; sort=DownloadSort(); replaceItems([]); folders=[]; counts=[:]
        selection=[]; visibleAnchor=nil; busyIDs=[]; operations=[:]; sortSaving=false; error=nil; dirty=true
    }
    public func selectTarget(_ target: DownloadLibraryTarget) async {
        guard target != self.target else { return }
        revision=UUID(); hasLoaded=false; self.target=target; selection=[]; visibleAnchor=nil; replaceItems([]); dirty=true
        await refresh(force:true)
    }
    func check(_ scope: SessionScope) async throws {
        try await SessionGuard(provider: sessions).check(scope)
    }
    func present(_ failure: any Error) {
        if failure as? AppError == .staleSession {
            error = .staleSession; replaceItems([]); folders=[]; counts=[:]; selection=[]; visibleAnchor=nil
        } else if failure as? DownloadLibraryError == .conflict { error = .conflict }
        else if failure as? DownloadLibraryError == .primaryHasRetainedCopies { error = .primaryHasRetainedCopies }
        else { error = .unavailable }
    }
    public func refresh(force: Bool = false) async {
        _ = await refreshSnapshot(force: force)
    }

    func refreshSnapshot(force: Bool) async -> Bool {
        guard busyIDs.isEmpty, !sortSaving else { dirty=true; return false }
        let ticket=UUID(), scope=scope, target=target, needsFull=force || dirty, dirtyTicket=dirtyRevision
        revision=ticket; loading = !hasLoaded
        defer { if revision == ticket { loading=false } }
        do {
            try await check(scope)
            let result=try await repository.load(target:target,scope:scope,force:needsFull)
            let projected: [UUID: DownloadBatchCandidate]
            if result.items.contains(where: { $0.state != .completed }), let controller = controls as? any DownloadBatchControlling {
                projected = (try? await controller.candidates(scope: scope)) ?? [:]
            } else { projected = [:] }
            try await check(scope)
            guard revision == ticket, self.scope == scope else { return false }
            if candidates != projected { candidates = projected }
            if result.target != self.target { selection=[]; visibleAnchor=nil }
            // Do not invalidate SwiftUI rows during a swipe for identical poll results.
            if self.target != result.target { self.target=result.target }
            if sort != result.sort { sort=result.sort }
            if folders != result.folders { folders=result.folders }
            if counts != result.counts { counts=result.counts }
            if items != result.items {
                replaceItems(result.items)
                let ids = itemIDs
                let retainedSelection = selection.intersection(ids)
                if retainedSelection != selection { selection = retainedSelection }
                if let anchor = visibleAnchor, !ids.contains(anchor) { visibleAnchor = nil }
            }
            if dirtyRevision == dirtyTicket { dirty=false }; hasLoaded=true; error=nil
            return true
        } catch is CancellationError {} catch AppError.cancelled {} catch {
            if revision == ticket, self.scope == scope { present(error) }
        }
        return false
    }
    public func setSort(_ value: DownloadSort) async {
        guard !sortSaving, busyIDs.isEmpty else { return }
        let ticket=UUID(), scope=scope, target=target
        revision=ticket; sortSaving=true; loading=false
        var saved=false
        do {
            try await check(scope)
            try await repository.saveSort(value,target:target,scope:scope)
            try await check(scope)
            saved=true
            if revision == ticket, self.scope == scope { sort=value; dirty=true; error=nil }
        } catch is CancellationError {} catch {
            if revision == ticket, self.scope == scope { present(error) }
        }
        if self.scope == scope {
            sortSaving=false
            if saved && (revision == ticket || self.target != target) { await refresh(force:true) }
        }
    }
    public func operate(_ action: DownloadLibraryControl, id: UUID) async {
        guard !batching, items.contains(where: { $0.jobID == id }), !busyIDs.contains(id) else { return }
        let operation=UUID(), scope=scope
        operations[id]=operation; busyIDs.insert(id); revision=UUID(); loading=false
        do {
            try await check(scope)
            try await controls.control(action,id:id,scope:scope)
            try await check(scope)
            if self.scope == scope { error=nil }
        } catch is CancellationError {} catch {
            if self.scope == scope { present(error) }
        }
        guard operations[id] == operation else { return }
        operations.removeValue(forKey:id); busyIDs.remove(id); dirty=true
        // A failed control keeps its error until an explicit refresh; success refreshes once.
        if error == nil, busyIDs.isEmpty { await refresh(force:true) }
    }
    /// Delete only the confirmed IDs still in this list, returning the number left undeleted.
    func deleteConfirmed(_ confirmation: DownloadDeleteConfirmation) async -> Int {
        let selection = confirmation.jobIDs
        guard !sortSaving, busyIDs.isEmpty else { return selection.count }
        let ids = items.map(\.jobID).filter(selection.contains)
        guard let firstID = ids.first else { return 0 }

        let operation = UUID(), scope = scope
        for id in ids { operations[id] = operation }
        busyIDs.formUnion(ids)
        revision = UUID()
        loading = false

        var remaining = ids.count
        var staleSession = false
        for id in ids {
            do {
                if id != firstID { try await check(scope) }
                guard operations[id] == operation else { return remaining }
                try await controls.control(.delete, id: id, scope: scope)
                try await check(scope)
                remaining -= 1
            } catch AppError.staleSession {
                staleSession = true
                break
            } catch is CancellationError {
                break
            } catch {
                // A failure on one job does not prevent deleting other confirmed jobs.
                continue
            }
        }

        guard operations[firstID] == operation else { return remaining }
        for id in ids { operations.removeValue(forKey: id) }
        busyIDs.subtract(ids)
        markDirty()
        if staleSession {
            present(AppError.staleSession)
        } else if !Task.isCancelled {
            await refresh(force: true)
        }
        return remaining
    }
    /// D09 must call on visibility/scene transitions; no timer starts in init.
    public func setActivity(visible: Bool, foreground: Bool, refreshImmediately: Bool = true) {
        let shouldPoll=visible && foreground
        guard shouldPoll != polling else { return }
        activity=UUID(); let ticket=activity
        pollTask?.cancel(); pollTask=nil; polling=shouldPoll
        if !shouldPoll { revision=UUID(); loading=false; return }
        pollTask=Task { [weak self, waitForPoll] in
            if !refreshImmediately {
                do { try await waitForPoll() } catch { return }
            }
            while !Task.isCancelled {
                guard self?.activity == ticket else { return }
                await self?.refresh()
                guard !Task.isCancelled, self?.activity == ticket else { return }
                do { try await waitForPoll() } catch { break }
            }
        }
    }
    isolated deinit { pollTask?.cancel() }
}