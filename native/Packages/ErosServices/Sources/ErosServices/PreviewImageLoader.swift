import Foundation
import ErosCore
import ErosNetworking

/// Small preview-only memory cache. Never inject account credentials into media requests.
public actor PreviewImageLoader {
    public static let productionPolicy = NetworkPolicy(mediaHosts: ["ehgt.org", "s.exhentai.org"], allowHathThumbnailSprites: true)
    private struct Key: Hashable { let url: URL; let scope: SessionScope }
    public let diskCache: PreviewRasterDiskCache?
    private let client: HTTPClient
    private let sessions: any SessionProvider
    private let policy: NetworkPolicy
    private var cache: ReaderMemoryCache<Key, Data>
    private struct Transfer {
        let id: UUID
        let task: Task<Data, any Error>
        var consumers: Set<UUID>
    }
    private var pending: [Key: Transfer] = [:]
    private var cacheEpoch: UInt64 = 0
    public init(sessions: any SessionProvider, policy: NetworkPolicy, transport: (any HTTPTransport)? = nil, cacheMaximumBytes: Int = 32 * 1024 * 1024, cacheMaximumCount: Int = 256, diskCacheRoot: URL? = nil) {
        self.sessions = sessions; self.policy = policy
        diskCache = diskCacheRoot.map { PreviewRasterDiskCache(root: $0, sessions: sessions) }
        cache = ReaderMemoryCache(maximumCost: cacheMaximumBytes, maximumCount: cacheMaximumCount)
        client = HTTPClient(transport: transport ?? URLSessionTransport(policy: policy), policy: policy)
    }
    /// Known static thumbnail routes only. Never translate gallery, account or arbitrary URLs.
    public static func publicMirror(for url: URL) -> URL? {
        guard url.scheme == "https", url.host == "s.exhentai.org", url.user == nil, url.password == nil,
              url.port == nil || url.port == 443, url.query == nil, url.fragment == nil else { return nil }
        let path = url.path
        let modern = #"^/w/[0-9a-f]{2}/[0-9a-f]{3}/[0-9a-f]{5}-[A-Za-z0-9_-]{1,64}\.(webp|jpg|png|gif)$"#
        let legacy = #"^/t/[0-9a-f]{2}/[0-9a-f]{2}/[0-9a-f]{40}-[0-9]+-[0-9]+-[0-9]+-[A-Za-z0-9_]+\.(jpg|png|gif)$"#
        let target: String
        if path.range(of: modern, options: .regularExpression) != nil { target = path }
        else if path.range(of: legacy, options: .regularExpression) != nil { target = String(path.dropFirst(2)) }
        else { return nil }
        var parts = URLComponents(); parts.scheme = "https"; parts.host = "ehgt.org"; parts.path = target
        return parts.url
    }
    public func validate(scope: SessionScope) async throws {
        try Task.checkCancellation()
        guard try await sessions.current().scope == scope else { throw AppError.staleSession }
    }
    public func clearCache() {
        cacheEpoch &+= 1
        for work in pending.values { work.task.cancel() }
        pending.removeAll()
        cache.clear()
    }

    public func load(url: URL, scope: SessionScope) async throws -> Data {
        let epoch = cacheEpoch
        let session = try await sessions.current()
        try Task.checkCancellation()
        guard epoch == cacheEpoch else { throw CancellationError() }
        guard session.scope == scope else { throw AppError.staleSession }
        let key = Key(url: url, scope: scope)
        if let value = cache.value(for: key) { return value }
        guard session.permitsNetwork else { throw AppError.authenticationRequired }

        // Claim the key before the next suspension. A caller owns only its subscription.
        let consumer = UUID()
        let work: Transfer
        if var current = pending[key] {
            current.consumers.insert(consumer)
            work = current
        } else {
            let id = UUID()
            work = Transfer(id: id, task: Task { try await self.fetch(key, id: id) }, consumers: [consumer])
        }
        pending[key] = work
        defer { release(key, id: work.id, consumer: consumer) }
        return try await withTaskCancellationHandler {
            let value = try await work.task.value
            try await validate(scope: scope)
            try Task.checkCancellation()
            guard pending[key]?.id == work.id else { throw CancellationError() }
            return value
        } onCancel: {
            Task { await self.release(key, id: work.id, consumer: consumer) }
        }
    }

    private func release(_ key: Key, id: UUID, consumer: UUID) {
        guard var work = pending[key], work.id == id, work.consumers.remove(consumer) != nil else { return }
        if work.consumers.isEmpty {
            pending[key] = nil
            work.task.cancel()
        } else {
            pending[key] = work
        }
    }

    private func checkTransfer(_ key: Key, id: UUID) async throws {
        try Task.checkCancellation()
        let current = try await sessions.current()
        try Task.checkCancellation()
        guard pending[key]?.id == id else { throw CancellationError() }
        guard current.scope == key.scope else { throw AppError.staleSession }
        guard current.permitsNetwork else { throw AppError.authenticationRequired }
    }

    private func fetch(_ key: Key, id: UUID) async throws -> Data {
        let builder = EndpointBuilder(policy: policy)
        let request = try builder.media(url: key.url, scope: key.scope)
        try await checkTransfer(key, id: id)
        let result: HTTPResponse
        do { result = try await client.send(request, expecting: .image) }
        catch {
            guard let failure = error as? AppError, let mirror = Self.publicMirror(for: key.url) else { throw error }
            switch failure {
            case .imageExpired, .accessDenied, .transport:
                try await checkTransfer(key, id: id)
                result = try await client.send(builder.media(url: mirror, scope: key.scope), expecting: .image)
            default: throw error
            }
        }
        guard result.body.count <= NetworkPolicy.maximumPreviewBytes else { throw AppError.unsupportedContent }
        try await checkTransfer(key, id: id)
        cache.insert(result.body, for: key, cost: result.body.count)
        return result.body
    }
}
