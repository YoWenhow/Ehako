import Foundation
import ErosCore

public enum DownloadFilterInput<Value: Equatable & Sendable>: Equatable, Sendable {
    case loading, failed, ready(Value)
}

/// Only inputs that can change membership participate in a search. Progress and order are row data.
public struct DownloadListQuery: Equatable, Sendable {
    let content: UUID
    let scope: SessionScope
    let target: DownloadLibraryTarget
    let term: String
    let filters: DownloadFilters
    let translations: DownloadFilterInput<String?>
    let reading: DownloadFilterInput<Set<GalleryID>>
    let rules: DownloadFilterInput<[LocalDisplayRule]>

    var unfiltered: Bool { term.isEmpty && filters == DownloadFilters() && rules == .ready([]) }
}

public struct DownloadListResults: Sendable {
    public enum Status: Equatable, Sendable {
        case loading, ready, readingFailed, rulesFailed, translationFailed, searchFailed
    }

    public let status: Status
    public let ids: Set<UUID>
    public let allHidden: Bool
    public internal(set) var items: [DownloadLibraryItem]
    public var ready: Bool { status == .ready }

    init(_ status: Status, ids: Set<UUID> = [], allHidden: Bool = false, items: [DownloadLibraryItem] = []) {
        self.status = status
        self.ids = ids
        self.allHidden = allHidden
        self.items = items
    }
}

public struct DownloadDeleteConfirmation: Identifiable, Sendable {
    public let id = UUID()
    public let jobIDs: Set<UUID>
    let query: DownloadListQuery
    let membership: [UUID: DownloadLibraryRevision]
}

extension DownloadLibraryViewModel {
    public func query(_ term: String, filters: DownloadFilters = .init(),
                      translations: DownloadFilterInput<String?> = .ready(nil),
                      reading: DownloadFilterInput<Set<GalleryID>> = .loading,
                      rules: DownloadFilterInput<[LocalDisplayRule]> = .ready([])) -> DownloadListQuery {
        let word = term.trimmingCharacters(in: .whitespacesAndNewlines)
        return DownloadListQuery(content: searchContent, scope: scope, target: target, term: word,
            filters: filters, translations: word.isEmpty ? .ready(nil) : translations,
            reading: filters.hasRecord == nil ? .ready([]) : reading, rules: rules)
    }

    public func results(for query: DownloadListQuery) -> DownloadListResults {
        guard current(query) else { return .init(.loading) }
        if query.unfiltered || items.isEmpty { return .init(.ready, ids: itemIDs, items: items) }
        guard let match = filtered, match.query == query else { return .init(.loading) }
        return match.result
    }

    private func current(_ query: DownloadListQuery) -> Bool {
        scope == query.scope && target == query.target && query.content == searchContent
    }

    public func search(_ query: DownloadListQuery, retry: Bool = false,
                       lookup: @MainActor (Set<TagTranslationKey>) async throws -> [TagTranslationKey: String]) async {
        guard !Task.isCancelled, current(query) else { return }
        let ticket = UUID()
        searchTicket = ticket
        if query.unfiltered || items.isEmpty {
            if filtered != nil { filtered = nil }
            return
        }
        if !retry, filtered?.query == query { return }
        let input = items
        func active() -> Bool { !Task.isCancelled && ticket == searchTicket && current(query) }
        guard case .ready(let read) = query.reading else {
            filtered = (query, .init(query.reading == .failed ? .readingFailed : .loading))
            return
        }
        guard case .ready(let rules) = query.rules else {
            filtered = (query, .init(query.rules == .failed ? .rulesFailed : .loading))
            return
        }

        var status = DownloadListResults.Status.ready
        var names: [TagTranslationKey: String] = [:]
        if query.translations != .ready(nil) {
            if case .ready(let version?) = query.translations, let cached = searchNames, cached.version == version {
                names = cached.values
            } else {
                let keys = await Self.translationKeys(input)
                guard active() else { return }
                if !keys.isEmpty {
                    switch query.translations {
                    case .ready(let version?):
                        do {
                            names = try await lookup(keys)
                            guard active() else { return }
                            searchNames = (version, names)
                        } catch {
                            guard active() else { return }
                            status = .translationFailed
                        }
                    case .loading: status = .loading
                    case .failed: status = .translationFailed
                    case .ready(nil): break
                    }
                }
            }
        }

        let matches = await Self.match(input, query: query, names: names, read: read, rules: rules)
        guard active() else { return }
        do {
            try await check(query.scope)
        } catch {
            guard active() else { return }
            if error as? AppError == .staleSession { present(error) }
            else { filtered = (query, .init(.searchFailed)) }
            return
        }
        guard active() else { return }
        filtered = (query, .init(status, ids: matches.ids, allHidden: matches.allHidden,
                                 items: items.filter { matches.ids.contains($0.jobID) }))
        if status == .ready { setSelection(selection.intersection(matches.ids)) }
    }

    @concurrent private static func translationKeys(_ items: [DownloadLibraryItem]) async -> Set<TagTranslationKey> {
        var keys: Set<TagTranslationKey> = []
        for item in items {
            if Task.isCancelled { return [] }
            keys.formUnion(item.searchKeys)
        }
        return keys
    }

    @concurrent private static func match(_ items: [DownloadLibraryItem], query: DownloadListQuery,
                                         names: [TagTranslationKey: String], read: Set<GalleryID>,
                                         rules: [LocalDisplayRule]) async -> (ids: Set<UUID>, allHidden: Bool) {
        var ids = Set<UUID>()
        var matched = false
        for item in items {
            if Task.isCancelled { break }
            let hasRecord = read.contains(item.summary.reference.key.galleryID)
            guard query.filters.includes(item, read: hasRecord, query: query.term, names: names) else { continue }
            matched = true
            if !rules.isEmpty && LocalRuleEvaluator.evaluate(item.summary, rules: rules,
                                                             account: query.scope.storage.accountID).hidden { continue }
            ids.insert(item.jobID)
        }
        return (ids, matched && ids.isEmpty)
    }

    public func confirmDeletion(in query: DownloadListQuery) -> DownloadDeleteConfirmation? {
        let result = results(for: query)
        guard result.ready, !selection.isEmpty, selection.isSubset(of: result.ids) else { return nil }
        let membership = Dictionary(uniqueKeysWithValues: result.items.compactMap {
            selection.contains($0.jobID) ? ($0.jobID, $0.membershipRevision) : nil
        })
        return DownloadDeleteConfirmation(jobIDs: selection, query: query, membership: membership)
    }

    /// A move may have committed since the last poll. Refresh once before the first deletion.
    /// Later removals must not invalidate the rest of this already-confirmed group.
    public func deleteSelected(_ confirmation: DownloadDeleteConfirmation,
                               currentQuery: @MainActor () -> DownloadListQuery?) async -> Int? {
        guard currentQuery() == confirmation.query, current(confirmation.query),
              await refreshSnapshot(force: false),
              currentQuery() == confirmation.query,
              let latest = confirmDeletion(in: confirmation.query),
              latest.membership == confirmation.membership else { return nil }
        return await deleteConfirmed(confirmation)
    }
}
