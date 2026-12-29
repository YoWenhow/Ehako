import ErosCore

/// One projection per list. Every consumer (including page entrance and pagination) uses the
/// same hidden keys. Progress and order change the visible rows, not the decision for a gallery.
@MainActor public final class GalleryRuleFilter<Row: Equatable> {
    public struct Result {
        public let visible: [Row]
        public let hidden: Set<GalleryKey>
        public let galleryIDs: Set<GalleryID>
    }

    private let summary: (Row) -> GallerySummary
    private var previous: (rows: [Row], rules: [LocalDisplayRule], account: AccountID,
                           tags: [GalleryKey: [TagGroup]], result: Result)?

    public init(summary: @escaping (Row) -> GallerySummary) { self.summary = summary }

    public func apply(_ rows: [Row], rules: [LocalDisplayRule], account: AccountID,
                      completeTags: [GalleryKey: [TagGroup]] = [:]) -> Result {
        let cached = previous.flatMap {
            $0.account == account && $0.rules == rules && $0.tags == completeTags ? $0 : nil
        }
        if let cached, cached.rows == rows { return cached.result }
        let hidden: Set<GalleryKey>
        if rules.contains(where: { $0.enabled && $0.account == account && $0.kind != .commentAuthor }) {
            if let cached, sameGalleries(cached.rows, rows) {
                hidden = cached.result.hidden
            } else {
                hidden = LocalRuleEvaluator.hiddenKeys(in: rows.map(summary), rules: rules,
                                                       account: account, completeTags: completeTags)
            }
        } else { hidden = [] }
        let visible = hidden.isEmpty ? rows : rows.filter { !hidden.contains(summary($0).reference.key) }
        let result = Result(visible: visible, hidden: hidden,
                            galleryIDs: Set(visible.map { summary($0).reference.key.galleryID }))
        previous = (rows, rules, account, completeTags, result)
        return result
    }

    private func sameGalleries(_ old: [Row], _ current: [Row]) -> Bool {
        guard old.count == current.count else { return false }
        if zip(old, current).allSatisfy({ summary($0) == summary($1) }) { return true }
        var positions = [GalleryKey: Int](minimumCapacity: old.count)
        for i in old.indices { positions[summary(old[i]).reference.key] = i }
        for row in current {
            let item = summary(row)
            guard let i = positions.removeValue(forKey: item.reference.key),
                  summary(old[i]) == item else { return false }
        }
        return true
    }
}
