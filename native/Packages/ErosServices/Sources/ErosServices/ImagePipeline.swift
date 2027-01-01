import Foundation
import ErosCore
import ErosNetworking

public protocol LocalReaderFiles: Sendable {
    var pinsSelectionPerDocument: Bool { get }
    func file(reference: GalleryReference, index: PageIndex, scope: StorageScope) async throws -> URL?
    func selection(reference: GalleryReference, scope: StorageScope) async throws -> LocalReaderSelection
}

public struct LocalReaderSelection: Sendable {
    public let jobID: UUID?
    let file: @Sendable (PageIndex) async throws -> URL?
    let verifiedBytes: (@Sendable (PageIndex) async throws -> Data?)?

    public init(jobID: UUID?, verifiedBytes: (@Sendable (PageIndex) async throws -> Data?)? = nil,
                file: @escaping @Sendable (PageIndex) async throws -> URL?) {
        self.jobID = jobID
        self.file = file
        self.verifiedBytes = verifiedBytes
    }
}

public extension LocalReaderFiles {
    var pinsSelectionPerDocument: Bool { false }

    func selection(reference: GalleryReference, scope: StorageScope) async throws -> LocalReaderSelection {
        LocalReaderSelection(jobID: nil) { index in
            try await file(reference: reference, index: index, scope: scope)
        }
    }
}

public struct NoLocalReaderFiles: LocalReaderFiles {
    public init() {}
    public func file(reference: GalleryReference, index: PageIndex, scope: StorageScope) async throws -> URL? { nil }
}

/// Shared compressed transfer/cache layer. Decoding belongs to the platform
/// adapter. Identity never includes signed image URLs or gallery tokens.
public actor ImagePipeline {
    public static let productionPolicy = NetworkPolicy(mediaHosts: ["ehgt.org", "s.exhentai.org"], allowHathReaderImages: true)
    public static let maximumBytes = 24 * 1024 * 1024
    private struct Key: Hashable, Sendable {
        let scope: SessionScope
        let reference: GalleryReference
        let index: PageIndex
        var localJobID: UUID? = nil
    }
    private struct Pending { let id: UUID; let task: Task<Data, any Error>; var consumers: Set<UUID> }
    private struct PrefetchSubscription {
        let key: Key
        let ticket: UUID
        let consumer: UUID
    }
    private enum PrefetchUnavailable: Error { case downloadOccupied }
    private let resolver: any ImagePageResolver
    private let sessions: SessionGuard
    private let local: any LocalReaderFiles
    private let client: HTTPClient
    private let root: URL
    private var budget: Int
    private var budgetConfigured = false
    private let offlineLoad: (@Sendable (PageIndex) async throws -> Data)?
    nonisolated var isOffline: Bool { offlineLoad != nil }
    private var pending: [Key: [UUID: Pending]] = [:]
    private var latest: [Key: UUID] = [:]
    private var failedWrite: (Key, ContinuousClock.Instant)?
    private let displayDownloads: DisplayDownloadActivity?
    private let storageLease: StorageLease?
    private var visibleLoads = 0
    private var prefetchRevision = UUID()
    private var warmingWindow = false
    private var speculative: [UUID: PrefetchSubscription] = [:]
    private var warmingPages: Set<Key> = []
    private var mediaInFlight: [UUID: Key] = [:]
    public init(resolver: any ImagePageResolver, sessions: any SessionProvider, cacheRoot: URL,
                local: any LocalReaderFiles = NoLocalReaderFiles(), transport: (any HTTPTransport)? = nil,
                policy: NetworkPolicy = ImagePipeline.productionPolicy, diskBudget: Int = 256 * 1024 * 1024,
                offlineLoad: (@Sendable (PageIndex) async throws -> Data)? = nil, displayDownloads: DisplayDownloadActivity? = nil,
                storageLease: StorageLease? = nil) {
        self.offlineLoad = offlineLoad
        self.displayDownloads = displayDownloads
        self.storageLease = storageLease
        self.resolver = resolver; self.sessions = SessionGuard(provider: sessions); self.root = cacheRoot
        self.local = local; budget = diskBudget
        client = HTTPClient(transport: transport ?? BoundedImageTransport(policy: policy), policy: policy)
    }
    private func cacheURL(_ key: Key) -> URL {
        root.appendingPathComponent(key.scope.storage.accountID.value.uuidString)
            .appendingPathComponent(key.scope.storage.site.rawValue)
            .appendingPathComponent(String(key.reference.key.galleryID.value))
            .appendingPathComponent("\(key.index.value)-screen.img")
    }
    public func discardCached(document: ReaderDocument, index: PageIndex) async throws {
        try await sessions.check(document.scope)
        if offlineLoad != nil { return }
        let key = Key(scope: document.scope, reference: document.reference, index: index)
        // Permanent download files are never deleted by reader recovery.
        let url = cacheURL(key)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    public func setDiskBudget(mebibytes: Int) async throws {
        guard [0, 64, 128, 256, 512].contains(mebibytes) else { throw AppError.invalidInput }
        let bytes = mebibytes * 1024 * 1024
        guard !budgetConfigured || budget != bytes else { return }
        budget = bytes
        try await trimCache(afterWrite:false)
        budgetConfigured = true
    }
    public func cacheBytes(scope: SessionScope) async throws -> Int64 {
        try await sessions.check(scope)
        let value = try LocalDiskUsage.bytes(in: root.appendingPathComponent(scope.storage.accountID.value.uuidString))
        try await sessions.check(scope); return value
    }
    public func clearCache(scope: SessionScope) async throws {
        try await sessions.check(scope)
        prefetchRevision = UUID()
        for subscription in speculative.values where subscription.key.scope.storage.accountID == scope.storage.accountID {
            release(subscription)
        }
        for (key, values) in pending where key.scope.storage.accountID == scope.storage.accountID {
            for value in values.values { value.task.cancel() }
            pending.removeValue(forKey: key); latest.removeValue(forKey: key)
        }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let target = base.appendingPathComponent(scope.storage.accountID.value.uuidString)
        guard target.resolvingSymlinksInPath() == target else { throw AppError.accessDenied }
        if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
    }
    /// Foreground readers are scoped to the visible account. Persistent download
    /// media tickets are owned separately and are not cancelled by this pool.
    public func cancelPendingRequests() {
        prefetchRevision = UUID()
        for subscription in speculative.values { release(subscription) }
        for values in pending.values { for work in values.values { work.task.cancel() } }
        pending.removeAll(); latest.removeAll()
    }
    public func load(document: ReaderDocument, index: PageIndex, bypassCache: Bool = false,
                     pairedWith peer: PageIndex? = nil,
                     onMediaStart: (@MainActor @Sendable () -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        prefetchRevision = UUID()
        visibleLoads += 1
        defer { visibleLoads -= 1 }
        return try await load(document: document, index: index, bypassCache: bypassCache,
                              prefetchAt: nil, pairedWith: peer, onMediaStart: onMediaStart)
    }

    /// The caller owns the window's task. A superseded window can be cancelled
    /// without cancelling any visible subscriber to its transfer.
    public func prefetch(document: ReaderDocument, after visiblePages: [Int], pageCount: Int, limit: Int) async {
        let pages = ReaderPrefetchWindow.pages(after: visiblePages, pageCount: pageCount, limit: limit)
        guard !pages.isEmpty, !warmingWindow, warmingPages.isEmpty, visibleLoads == 0 else { return }
        let revision = prefetchRevision
        warmingWindow = true
        defer { warmingWindow = false }
        for value in pages {
            guard let index = try? PageIndex(value), await prefetchPage(document: document, index: index, revision: revision).completed else { return }
        }
    }

    /// A reader window can retain the current page while its other pages change.
    public func prefetch(document: ReaderDocument, index: PageIndex) async -> Bool {
        await prefetchData(document: document, index: index).completed
    }

    func prefetchData(document: ReaderDocument, index: PageIndex) async -> (completed: Bool, data: Data?) {
        let key = Key(scope: document.scope, reference: document.reference, index: index)
        guard !warmingWindow, warmingPages.count < 2, warmingPages.insert(key).inserted else { return (false, nil) }
        defer { warmingPages.remove(key) }
        return await prefetchPage(document: document, index: index, revision: prefetchRevision)
    }

    private func canPrefetch(_ document: ReaderDocument, index: PageIndex) -> Bool {
        if visibleLoads == 0 { return true }
        guard visibleLoads == 1, mediaInFlight.count == 1, let (id, current) = mediaInFlight.first,
              pending[current]?[id]?.consumers.contains(where: { speculative[$0] == nil }) == true else { return false }
        return current.scope == document.scope && current.reference == document.reference &&
            index.value == current.index.value + 1
    }

    private func prefetchPage(document: ReaderDocument, index: PageIndex, revision: UUID) async
        -> (completed: Bool, data: Data?) {
        guard !Task.isCancelled, canPrefetch(document, index: index), prefetchRevision == revision else { return (false, nil) }
        do {
            let data = try await load(document: document, index: index, bypassCache: false, prefetchAt: revision)
            // Foreground joins fence future admissions. A sibling still
            // subscribed to its own ticket can deliver the bytes it received.
            guard !Task.isCancelled else { return (false, nil) }
            return (true, data)
        } catch PrefetchUnavailable.downloadOccupied { return (true, nil) }
        catch AppError.notFound where offlineLoad != nil { return (true, nil) }
        catch { return (false, nil) }
    }

    private func load(document: ReaderDocument, index: PageIndex, bypassCache: Bool, prefetchAt revision: UUID?,
                      pairedWith peer: PageIndex? = nil,
                      onMediaStart: (@MainActor @Sendable () -> Void)? = nil) async throws -> Data {
        try storageLease?.check()
        let isPrefetch = revision != nil
        try await sessions.check(document.scope)
        if !isPrefetch {
            for subscription in speculative.values where subscription.key.scope != document.scope ||
                subscription.key.reference != document.reference {
                release(subscription)
            }
        }
        let selected = try await localSelection(for: document)
        let key = Key(scope: document.scope, reference: document.reference, index: index, localJobID: selected?.jobID)
        try await sessions.check(key.scope)
        try storageLease?.check()
        if let revision, revision != prefetchRevision || !canPrefetch(document, index: index) { throw CancellationError() }

        let consumer = UUID()
        let id: UUID
        if !bypassCache, let current = latest[key], pending[key]?[current] != nil, permitsTransfer(key, id: current) {
            id = current
        } else {
            id = UUID()
        }
        if isPrefetch {
            let subscription = PrefetchSubscription(key: key, ticket: id, consumer: consumer)
            if let displayDownloads, offlineLoad == nil {
                let page = DisplayDownloadActivity.Page(account: key.scope.storage.accountID,
                    galleryID: key.reference.key.galleryID, index: index)
                let admitted = displayDownloads.admitPrefetch(page, id: consumer) { [weak self] in
                    Task { await self?.release(key, id: id, consumer: consumer) }
                }
                guard admitted else { throw PrefetchUnavailable.downloadOccupied }
            }
            speculative[consumer] = subscription
        }
        if pending[key]?[id] == nil {
            latest[key] = id
            // Retry creates a new ticket. Existing consumers can finish the old
            // transfer, while the write guard protects the replacement's cache.
            let task = Task(priority: isPrefetch ? .utility : nil) {
                try await self.fetch(key: key, document: document, local: selected,
                                     bypassCache: bypassCache, ticket: id, isPrefetch: isPrefetch,
                                     pairedWith: peer, onMediaStart: onMediaStart)
            }
            pending[key, default: [:]][id] = Pending(id: id, task: task, consumers: [])
        }
        pending[key]![id]!.consumers.insert(consumer)
        let work = pending[key]![id]!
        // Join a matching ticket before releasing the speculative consumer so
        // a page becoming visible keeps its in-flight transfer.
        if !isPrefetch {
            for subscription in speculative.values where subscription.key.scope == document.scope &&
                subscription.key.reference == document.reference && subscription.key.index == index {
                release(subscription)
            }
        }
        defer { release(key, id: id, consumer: consumer) }
        return try await withTaskCancellationHandler {
            let data = try await work.task.value
            try await sessions.check(key.scope)
            try Task.checkCancellation()
            try storageLease?.check()
            guard pending[key]?[id]?.consumers.contains(consumer) == true else { throw CancellationError() }
            if isPrefetch, !permitsTransfer(key, id: id) { throw PrefetchUnavailable.downloadOccupied }
            return data
        } onCancel: { Task { await self.release(key, id: id, consumer: consumer) } }
    }

    private func release(_ subscription: PrefetchSubscription) {
        release(subscription.key, id: subscription.ticket, consumer: subscription.consumer)
    }

    private func release(_ key: Key, id: UUID, consumer: UUID) {
        if speculative.removeValue(forKey: consumer) != nil { displayDownloads?.releasePrefetch(consumer) }
        guard var work = pending[key]?[id], work.consumers.remove(consumer) != nil else { return }
        if work.consumers.isEmpty { work.task.cancel(); pending[key]?.removeValue(forKey: id) }
        else { pending[key]?[id] = work }
        if pending[key]?.isEmpty == true {
            pending.removeValue(forKey: key); latest.removeValue(forKey: key)
        }
    }

    private func permitsTransfer(_ key: Key, id: UUID) -> Bool {
        guard offlineLoad == nil, let displayDownloads,
              let subscription = speculative.values.first(where: { $0.key == key && $0.ticket == id }) else { return true }
        return displayDownloads.permitsPrefetch(subscription.consumer)
    }

    private func checkTransfer(_ key: Key, id: UUID) throws {
        try Task.checkCancellation()
        try storageLease?.check()
        guard permitsTransfer(key, id: id) else { throw PrefetchUnavailable.downloadOccupied }
    }

    func hasSpeculativeConsumer(document: ReaderDocument, index: PageIndex) -> Bool {
        speculative.values.contains {
            $0.key.scope == document.scope && $0.key.reference == document.reference && $0.key.index == index
        }
    }

    private func read(_ url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= Self.maximumBytes else { return nil }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }
    private func mediaRequest(for resolution: ImageResolutionRequest) async throws -> HTTPRequest {
        let image: ResolvedImage
        if let live = resolver as? LiveImagePageResolver {
            let result = try await live.resolveForReader(resolution)
            if let origin = result.origin { return try HTTPRequest(readerOrigin: origin, for: resolution) }
            image = result.image
        } else {
            image = try await resolver.resolve(request: resolution)
        }
        guard image.scope == resolution.scope, image.page.reference == resolution.page.reference,
              image.page.index == resolution.page.index else { throw AppError.parseMismatch }
        // Never forward arbitrary resolver headers or credentials to media hosts.
        return HTTPRequest(id: UUID(), scope: resolution.scope, url: image.url, method: .get, headers: ["Accept": "image/*"])
    }

    private func localSelection(for document: ReaderDocument) async throws -> LocalReaderSelection? {
        guard offlineLoad == nil else { return nil }
        if local.pinsSelectionPerDocument { return try await document.localSelection(using: local) }
        return try await local.selection(reference: document.reference, scope: document.scope.storage)
    }

    /// Promoting a distant file into the bitmap window must not spend another
    /// image request if the compressed data was dropped or could not be cached.
    func cachedPrefetchData(document: ReaderDocument, index: PageIndex) async throws -> Data? {
        try await sessions.check(document.scope)
        let local = try await localSelection(for: document)
        let key = Key(scope: document.scope, reference: document.reference, index: index, localJobID: local?.jobID)
        try Task.checkCancellation()
        try storageLease?.check()
        let data = try await cachedData(key: key, local: local)
        try Task.checkCancellation()
        try storageLease?.check()
        return data
    }

    private func cachedData(key: Key, local: LocalReaderSelection?) async throws -> Data? {
        if let local {
            try storageLease?.admit()
            defer { storageLease?.finish() }
            let bytes: Data?
            if let read = local.verifiedBytes {
                bytes = try await read(key.index)
            } else if let url = try await local.file(key.index) {
                bytes = try read(url)
            } else {
                bytes = nil
            }
            if let data = bytes {
                try await sessions.check(key.scope)
                try storageLease?.check()
                return data
            }
        }
        if let data = try read(cacheURL(key)) {
            try await sessions.check(key.scope)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cacheURL(key).path)
            return data
        }
        return nil
    }

    private func fetch(key: Key, document: ReaderDocument, local: LocalReaderSelection?, bypassCache: Bool, ticket: UUID,
                       isPrefetch: Bool, pairedWith peer: PageIndex?,
                       onMediaStart: (@MainActor @Sendable () -> Void)?) async throws -> Data {
        try await sessions.check(key.scope)
        try checkTransfer(key, id: ticket)
        if let offlineLoad {
            let bytes = try await offlineLoad(key.index)
            try await sessions.check(key.scope)
            guard !bytes.isEmpty, bytes.count <= Self.maximumBytes else { throw AppError.unsupportedContent }
            return bytes
        }
        if !bypassCache {
            if let data = try await cachedData(key: key, local: local) { return data }
        } else if latest[key] == ticket { try? FileManager.default.removeItem(at: cacheURL(key)) }
        try await sessions.checkNetwork(key.scope)
        try checkTransfer(key, id: ticket)
        // Only a new foreground network request needs the shared slots.
        // Scrolling past disk hits and joining an existing transfer use none.
        if !isPrefetch {
            for subscription in speculative.values where subscription.key.index != peer {
                release(subscription)
            }
        }
        if !bypassCache, let failedWrite, failedWrite.0 == key, failedWrite.1.duration(to:.now) < .seconds(60) {
            self.failedWrite = nil
            OperationObservation.emit(.cacheRefetch)
        }
        let page = try await document.page(at: key.index)
        var reason: ImageResolutionReason = bypassCache ? .expiredURL : .initial
        for attempt in 0...1 {
            try await sessions.checkNetwork(key.scope)
            try checkTransfer(key, id: ticket)
            let request: HTTPRequest
            do { request = try await mediaRequest(for: ImageResolutionRequest(page: page, scope: key.scope, reason: reason)) }
            catch AppError.accessDenied { throw ReaderAccessFailure(.pageResolution) }
            await ReaderLog.record(.resolved, request: request.id, url: request.url, attempt: attempt)
            try await sessions.checkNetwork(key.scope)
            try checkTransfer(key, id: ticket)
            do {
                do { try client.classifier.policy.validate(request) }
                catch AppError.accessDenied {
                    await ReaderLog.record(.addressDenied, request: request.id, url: request.url, attempt: attempt)
                    throw ReaderAccessFailure(.mediaAddress)
                }
                TransferProgress.shared.begin(id:request.id.uuidString,owner:.reader(key.scope,key.reference.key.galleryID,key.index))
                defer { TransferProgress.shared.finish(id:request.id.uuidString) }
                mediaInFlight[ticket] = key
                // Give the first image a head start on shared links. Fast
                // responses open the normal window as soon as they are ready.
                let notification = onMediaStart.map { notify in
                    Task { @MainActor in
                        try await Task.sleep(for: .milliseconds(150))
                        notify()
                    }
                }
                defer {
                    notification?.cancel()
                    mediaInFlight[ticket] = nil
                }
                let response = try await client.send(request, expecting: .image, retryTransportFailures: false)
                try await sessions.check(key.scope)
                guard response.body.count <= Self.maximumBytes else { throw AppError.unsupportedContent }
                try await write(response.body, key: key, ticket: ticket)
                await ReaderLog.record(.mediaSuccess, request: request.id, attempt: attempt)
                return response.body
            } catch let failure as ReaderAccessFailure {
                await ReaderLog.record(.mediaRetry, request: request.id, attempt: attempt)
                guard attempt == 0 else { throw failure }
                reason = .expiredURL
            }
            catch AppError.transport(let code) where attempt == 0 && code == URLError.secureConnectionFailed.rawValue {
                // Only a failed media handshake can ask the resolver for a new source.
                // Certificate trust failures and catalogue reads never reach this branch.
                await ReaderLog.record(.mediaRetry, request: request.id, attempt: attempt,
                    transportCode: code, phase: "retryImageSource", failureKind: "transport")
                reason = .retryDownloadSource
            }
            catch AppError.transport(let code) where attempt == 0 && [-1001, -1004, -1005].contains(code) {
                // A dead peer must not consume three same-URL attempts below this retry.
                await ReaderLog.record(.mediaRetry, request: request.id, attempt: attempt, transportCode: code, phase: "transportReResolve", failureKind: "transport")
                reason = .expiredURL
            }
            catch AppError.imageExpired where attempt == 0 { reason = .expiredURL }
            catch AppError.accessDenied where attempt == 0 {
                // Media validation/redirect may reject a stale peer URL after a
                // reconnect. Re-resolve once; never follow the rejected address
                // or relax host rules. Resolver/page permission errors stay outside
                // this catch and propagate without retrying authentication.
                reason = .expiredURL
            }
            catch AppError.accessDenied { throw ReaderAccessFailure(.mediaResponse) }
        }
        throw AppError.imageExpired
    }
    private func write(_ data: Data, key: Key, ticket: UUID) async throws {
        try checkTransfer(key, id: ticket)
        guard latest[key] == ticket else { return }
        do {
            try persistCache(data, at:cacheURL(key))
            try await trimCache()
        } catch is CocoaError {
            failedWrite = (key,.now)
            OperationObservation.emit(.cacheFailure)
            AppLog.shared.scheduleOperation(area:"reader", phase:"cacheWrite", outcome:.failed(.init("READER_CACHE_IO")))
        }
        try await sessions.check(key.scope)
        try checkTransfer(key, id: ticket)
    }
    private func persistCache(_ data: Data, at url: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.deletingLastPathComponent().path)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
    private func trimCache(afterWrite: Bool = true) async throws {
        if try await ImageCacheBudget.shared.trimIfManaged(root: root, afterWrite:afterWrite) { return }
        guard budget > 0 else { return }
        try trimLocalCache()
    }
    private func trimLocalCache() throws {
        let manager = FileManager.default
        guard let files = manager.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]) else { return }
        var entries: [(URL, Int, Date)] = []
        for case let file as URL in files {
            let v = try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey])
            if v.isRegularFile == true { entries.append((file, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)) }
        }
        var total = entries.reduce(0) { $0 + $1.1 }
        guard total > budget else { return }
        for entry in entries.sorted(by: { $0.2 < $1.2 }) where total > budget {
            try manager.removeItem(at: entry.0); total -= entry.1
        }
    }
}
