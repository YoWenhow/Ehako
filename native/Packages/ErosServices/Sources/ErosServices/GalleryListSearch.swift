import Foundation
import Observation
import ErosCore

/// Local favorites and history share an account-scoped gallery identity. Keep the matching
/// revision separate from progress, display order and in-flight database reads.
@MainActor @Observable final class GalleryListSearch<Row: Equatable & Sendable> {
    enum Fields: Sendable { case titles, history }
    private let fields: Fields
    private let summary: @Sendable (Row) -> GallerySummary
    private(set) var items: [Row] = []
    private(set) var revision = UUID()
    private(set) var searching = false
    private(set) var failure: AppError?
    private(set) var term = ""
    private var matches: [Row]?
    private var request = UUID()
    var results: [Row] { term.isEmpty ? items : matches ?? [] }

    init(_ fields: Fields, summary: @escaping @Sendable (Row) -> GallerySummary) {
        self.fields = fields
        self.summary = summary
    }

    func complete(_ word: String) -> Bool {
        word.isEmpty || (word == term && matches != nil && failure == nil && !searching)
    }

    private func sameFields(_ a: Row, _ b: Row) -> Bool {
        let left = summary(a), right = summary(b)
        guard left.reference.key.galleryID == right.reference.key.galleryID, left.title == right.title,
              left.sourceTitles == right.sourceTitles else { return false }
        return fields == .titles || (left.uploader == right.uploader && left.listTags == right.listTags &&
                                     left.completeRuleTags == right.completeRuleTags)
    }

    private func sameContent(_ next: [Row]) -> Bool {
        guard items.count == next.count else { return false }
        if zip(items, next).allSatisfy(sameFields) { return true }
        let previous = Dictionary(uniqueKeysWithValues: items.indices.map { (summary(items[$0]).reference.key.galleryID, $0) })
        return next.allSatisfy { row in
            previous[summary(row).reference.key.galleryID].map { sameFields(items[$0], row) } ?? false
        }
    }

    func replace(with next: [Row]) {
        guard items != next else { return }
        if !term.isEmpty, sameContent(next) {
            if let matches { self.matches = rows(in: next, matching: Set(matches.map { summary($0).reference.key.galleryID })) }
        } else {
            revision = UUID()
            request = UUID()
            matches = nil
            searching = false
            failure = nil
        }
        items = next
    }

    func reset() {
        request = UUID()
        revision = UUID()
        items = []
        term = ""
        matches = nil
        searching = false
        failure = nil
    }

    private func rows(in all: [Row], matching ids: Set<GalleryID>) -> [Row] {
        all.filter { ids.contains(summary($0).reference.key.galleryID) }
    }

    func search(_ input: String, delay: Duration?, sessions: SessionGuard, scope: SessionScope) async {
        guard !Task.isCancelled else { return }
        let word = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if word == term && complete(word) { return }
        let ticket = UUID()
        request = ticket
        term = word
        failure = nil
        matches = nil
        searching = !word.isEmpty
        guard !word.isEmpty else { return }
        defer { if request == ticket { searching = false } }
        do {
            if let delay { try await Task.sleep(for: delay) }
            guard request == ticket else { return }
            let ids = try await Self.match(items, summary: summary, fields: fields, term: word)
            guard request == ticket, !Task.isCancelled else { return }
            try await sessions.check(scope)
            guard request == ticket, !Task.isCancelled else { return }
            matches = rows(in: items, matching: ids)
        } catch {
            guard request == ticket, !Task.isCancelled, !(error is CancellationError) else { return }
            let issue = error as? AppError ?? .unsupportedContent
            if issue == .staleSession { reset() }
            failure = issue
        }
    }

    @concurrent private static func match(_ entries: [Row], summary: @Sendable (Row) -> GallerySummary,
                                           fields: Fields, term: String) async throws -> Set<GalleryID> {
        var ids = Set<GalleryID>()
        for entry in entries {
            try Task.checkCancellation()
            let value = summary(entry)
            if value.titleContains(term) || (fields == .history && value.matchesHistoryMetadata(term)) {
                ids.insert(value.reference.key.galleryID)
            }
        }
        return ids
    }
}

private extension GallerySummary {
    func matchesHistoryMetadata(_ term: String) -> Bool {
        if uploader?.localizedStandardContains(term) == true { return true }
        return ((completeRuleTags ?? []) + (listTags ?? [])).contains { group in
            group.tags.contains { tag in
                tag.localizedStandardContains(term) ||
                    (group.namespace.map { "\($0):\(tag)".localizedStandardContains(term) } ?? false)
            }
        }
    }
}
