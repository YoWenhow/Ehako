import Foundation
import Observation
import ErosCore
import ErosPersistence

public struct HistoryEntry: Identifiable, Equatable, Sendable {
    public var id: GalleryID { progress.galleryID }
    public let summary: GallerySummary
    public let progress: ReadingProgress
    public var displayTitle: String {
        summary.displayTitle(preferred: .japanese)
    }
}

@MainActor @Observable public final class HistoryViewModel {
    private let list = GalleryListSearch<HistoryEntry>(.history) { $0.summary }
    public var items: [HistoryEntry] { list.items }
    public var searchRevision: UUID { list.revision }
    public var searching: Bool { list.searching }
    public var searchFailure: AppError? { list.failure }
    public var results: [HistoryEntry] { list.results }
    public private(set) var hasLoaded = false

    public func results(for term: String) -> [HistoryEntry] {
        term.isEmpty ? items : (list.term == term ? list.results : [])
    }
    public func searchComplete(_ term: String) -> Bool { list.complete(term) }
    public func search(_ query: String, delay: Duration? = nil) async {
        guard error != .staleSession else { return }
        await list.search(query, delay: delay, sessions: sessions, scope: scope)
        if list.failure == .staleSession { invalidateSession() }
    }
    private func invalidateSession() {
        stopMetadata()
        revision = UUID()
        loading = false
        mayResolveTitles = false
        error = .staleSession
        committedChange = nil
        list.reset()
    }

    public private(set) var loading = false
    public private(set) var changing = false
    public enum Change { case removed, cleared }
    public private(set) var committedChange: Change?
    public var failureMessage: String {
        if error == .staleSession { return "会话已变化，请返回后重新打开历史。" }
        if let committedChange {
            return committedChange == .removed ? "已删除，列表刷新失败。请重新读取。" : "已清空，列表刷新失败。请重新读取。"
        }
        if error == .parseMismatch { return "部分历史摘要无法读取，请重试。" }
        return "历史读取或修改失败，请重试。"
    }
    public private(set) var error: AppError?
    public let scope: SessionScope
    private let database: SQLiteDatabase
    private let sessions: SessionGuard
    private var revision = UUID()
    public private(set) var metadataPass = UUID()
    public private(set) var metadataFailures: Set<GalleryID> = []
    private let repository: (any GalleryRepository)?
    private var metadataActive = false
    private var mayResolveTitles = false
    private var metadataNetworkAvailable: Bool?
    private var metadataQueue: [GalleryID] = []
    private var attempted: Set<GalleryID> = []
    private var completedMetadata: Set<GalleryID> = []
    private var metadataTask: Task<Void, Never>?

    public init(database: SQLiteDatabase, sessions: any SessionProvider, scope: SessionScope,
                repository: (any GalleryRepository)? = nil, metadataNetworkAvailable: Bool? = true) {
        self.repository = repository
        self.metadataNetworkAvailable = metadataNetworkAvailable
        self.database = database; self.sessions = SessionGuard(provider: sessions); self.scope = scope
    }
    /// Subscribe before reading. The initial event covers commits while the reader was
    /// open, and the buffered event covers a final save that finishes after dismissal.
    public func observeProgress() async {
        let updates = await database.watchAccountProgress(account: scope.storage.accountID)
        for await _ in updates {
            guard !Task.isCancelled else { return }
            // The mutation starts a read after its own commit. Once that read is in flight,
            // a new subscription or later save must be able to supersede its snapshot.
            guard !changing || loading else { continue }
            await load()
            if error == .staleSession { return }
        }
    }

    public func load() async {
        stopMetadata()
        let ticket = UUID(); revision = ticket; loading = true; error = nil
        defer { if revision == ticket { loading = false; metadataPass = UUID() } }
        do {
            try await sessions.check(scope)
            let records = try await database.accountProgressList(account: scope.storage.accountID)
            var result: [HistoryEntry] = []
            var unreadableSummary = false
            result.reserveCapacity(records.count)
            for start in stride(from: 0, to: records.count, by: 256) {
                guard ticket == revision else { return }
                let batch = Array(records[start...].prefix(256))
                let summaries = try await database.historySummaries(account: scope.storage.accountID, records: batch)
                try Task.checkCancellation()
                for progress in batch {
                    guard let summary = summaries[progress.galleryID], let count = summary.pageCount,
                          progress.index.value < count.value else { unreadableSummary = true; continue }
                    result.append(HistoryEntry(summary: try summary.onSite(scope.storage.site), progress: progress))
                }
                if items.isEmpty, !result.isEmpty, records.count > start + batch.count {
                    try await sessions.check(scope)
                    guard ticket == revision, !Task.isCancelled else { return }
                    list.replace(with: result)
                }
            }
            let session = try await sessions.provider.current()
            try Task.checkCancellation()
            guard session.scope == scope else { throw AppError.staleSession }
            if ticket == revision {
                metadataActive = repository != nil && session.permitsNetwork && metadataNetworkAvailable != false
                mayResolveTitles = metadataActive
                attempted.removeAll()
                completedMetadata.removeAll()
                metadataFailures.removeAll()
                list.replace(with: result)
                hasLoaded = true
                committedChange = nil
                error = unreadableSummary ? .parseMismatch : nil
                AppLog.shared.scheduleOperation(area: "history", phase: "load",
                    outcome: unreadableSummary ? .recovered(AppDiagnosticCode("HISTORY_SUMMARY_PARTIAL")) : .succeeded,
                    request: ticket)
            }
        } catch {
            AppLog.shared.scheduleOperation(area: "history", phase: "load",
                outcome: ticket == revision && !Task.isCancelled ? .ended(with: error) : .cancelled, request: ticket)
            guard !(error is CancellationError) else { return }
            if ticket == revision {
                mayResolveTitles = false
                if committedChange != nil { OperationObservation.emit(.refreshFailure) }
                self.error = error as? AppError ?? .unsupportedContent
                if self.error == .staleSession { invalidateSession() }
            }
        }
    }
    public func setMetadataNetworkAvailability(_ available: Bool) {
        guard metadataNetworkAvailable != available else { return }
        let wasChecking = metadataNetworkAvailable == nil
        metadataNetworkAvailable = available
        if !available {
            mayResolveTitles = false
            stopMetadata()
        } else if wasChecking, metadataActive {
            metadataPass = UUID()
        }
    }

    public func isAwaitingMetadata(for entry: HistoryEntry) -> Bool {
        mayResolveTitles && entry.summary.sourceTitles == nil && entry.progress.scope == scope.storage &&
            !completedMetadata.contains(entry.id) && !metadataFailures.contains(entry.id)
    }

    /// Backfill old summaries without changing progress or republishing the list as covers arrive.
    public func rememberCoverSize(_ size: PixelSize, for entry: HistoryEntry) async {
        let original = entry.progress.scope
        guard entry.summary.coverSize == nil, let url = entry.summary.coverURL,
              original.accountID == scope.storage.accountID else { return }
        let reference = entry.summary.reference.onSite(original.site)
        do {
            try await sessions.check(scope)
            try Task.checkCancellation()
            try await database.fillCoverSize(size, url: url, reference: reference, scope: original)
        } catch {
            // An optional layout hint never interrupts reading or changes metadata retry state.
        }
    }

    /// Only visible rows missing tags or source titles are queued, one at a time; progress is unchanged.
    public func requestMetadata(_ id: GalleryID) {
        guard metadataActive, metadataNetworkAvailable == true, !loading, !changing, !attempted.contains(id),
              let entry = items.first(where: { $0.id == id }), entry.progress.scope == scope.storage,
              entry.summary.listTags == nil || entry.summary.sourceTitles == nil else { return }
        attempted.insert(id); metadataQueue.append(id)
        guard metadataTask == nil else { return }
        let pass = metadataPass
        metadataTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.metadataPass == pass { self.metadataTask = nil } }
            while !Task.isCancelled, self.metadataPass == pass, !self.metadataQueue.isEmpty {
                let id = self.metadataQueue.removeFirst()
                await self.enrich(id, pass: pass)
            }
        }
    }
    public func cancelQueuedMetadata(_ id: GalleryID) {
        if metadataQueue.contains(id) { metadataQueue.removeAll { $0 == id }; attempted.remove(id) }
    }
    public func stopMetadata() {
        metadataActive = false; metadataPass = UUID(); metadataTask?.cancel(); metadataTask = nil; metadataQueue = []
    }
    private func enrich(_ id: GalleryID, pass: UUID) async {
        guard let repository, let entry = items.first(where: { $0.id == id }) else { return }
        do {
            try await sessions.checkNetwork(scope)
            let detail = try await repository.detail(request: GalleryRequest(reference: entry.summary.reference, scope: scope))
            try await sessions.checkNetwork(scope)
            guard pass == metadataPass, let current = items.first(where: { $0.id == id }) else { return }
            guard detail.summary.reference.key == current.summary.reference.key else { throw AppError.parseMismatch }
            let old = current.summary, fresh = detail.summary
            // Preserve the historical count: old edition progress must remain valid.
            let summary = try GallerySummary(reference: old.reference, title: fresh.title, coverURL: fresh.coverURL ?? old.coverURL,
                category: fresh.category ?? old.category, uploader: fresh.uploader ?? old.uploader, pageCount: old.pageCount,
                rating: fresh.rating ?? old.rating, listTags: detail.tags, postedAt: fresh.postedAt ?? old.postedAt,
                sourceTitles: detail.sourceTitles ?? fresh.sourceTitles ?? old.sourceTitles,
                webtoonTagged: fresh.knownWebtoon ?? old.knownWebtoon,
                coverSize: fresh.coverSize ?? (fresh.coverURL == nil || fresh.coverURL == old.coverURL ? old.coverSize : nil))
            try await database.saveGallery(summary, scope: scope.storage)
            try await sessions.check(scope)
            guard pass == metadataPass, let index = items.firstIndex(where: { $0.id == id }) else { return }
            var updated = items
            updated[index] = HistoryEntry(summary: summary, progress: updated[index].progress)
            list.replace(with: updated)
            completedMetadata.insert(id)
        } catch {
            guard pass == metadataPass, !Task.isCancelled else { return }
            metadataFailures.insert(id)
            switch error as? AppError {
            case .transport, .rateLimited, .quotaExceeded, .authenticationRequired, .staleSession:
                mayResolveTitles = false
                metadataQueue.removeAll()
                metadataActive = false
            default: break
            }
        }
    }
    public func remove(_ id: GalleryID) async {
        await mutate(id: id)
    }
    /// UI must obtain explicit confirmation before invoking the scoped clear.
    public func clear() async { await mutate(id: nil) }
    private func mutate(id: GalleryID?) async {
        guard !changing else { return }; stopMetadata(); revision = UUID(); loading = false; changing = true; error = nil
        committedChange = nil
        defer { changing = false }
        do {
            try await sessions.check(scope)
            if let id { try await database.removeAccountProgress(galleryID: id, account: scope.storage.accountID) }
            else { try await database.clearAccountProgress(account: scope.storage.accountID) }
            try await sessions.check(scope)
            committedChange = id == nil ? .cleared : .removed
            list.replace(with: id.map { removed in items.filter { $0.id != removed } } ?? [])
            AppLog.shared.scheduleOperation(area: "history", phase: id == nil ? "clear" : "remove", outcome: .succeeded)
            await load()
        } catch {
            AppLog.shared.scheduleOperation(area: "history", phase: id == nil ? "clear" : "remove", outcome: .ended(with: error))
            self.error = error as? AppError ?? .unsupportedContent
            if self.error == .staleSession { invalidateSession() }
        }
    }
}
