import Foundation
import ErosCore

/// One instance per installed catalog and storage. Rows scheduled together share only
/// the pending query, so a later scroll or retry never depends on a long-lived name cache.
@MainActor public final class ListTranslationNames {
    public typealias Names = [TagTranslationKey: String]
    public let id = UUID()
    private let read: @Sendable (Set<TagTranslationKey>) async throws -> Names
    private var pending: Set<TagTranslationKey> = []
    private var scheduled: Task<Names, Never>?

    public init(read: @escaping @Sendable (Set<TagTranslationKey>) async throws -> Names) {
        self.read = read
    }

    public func request(_ keys: [TagTranslationKey]) -> Task<Names, Never> {
        pending.formUnion(keys)
        if let scheduled { return scheduled }
        let task = Task<Names, Never> {
            await Task.yield()
            let batch = pending
            pending = []
            scheduled = nil
            guard !batch.isEmpty else { return [:] }
            return (try? await read(batch)) ?? [:]
        }
        scheduled = task
        return task
    }
}
