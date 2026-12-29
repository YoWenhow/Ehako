import Foundation
import Testing
import ErosCore
import ErosServices

private actor LabelSource {
    private(set) var batches: [Set<TagTranslationKey>] = []
    func read(_ keys: Set<TagTranslationKey>) throws -> ListTranslationNames.Names {
        batches.append(keys)
        if batches.count == 2 { throw AppError.notFound }
        return Dictionary(uniqueKeysWithValues: keys.filter { $0.original != "missing" }.map { ($0, "译文") })
    }
}

@Test @MainActor func listNamesCombineOnlyPendingReadsAndAllowRetry() async throws {
    let a = try TagTranslationKey(namespace: "artist", original: "one")
    let b = try TagTranslationKey(namespace: "group", original: "one")
    let missing = try TagTranslationKey(namespace: "group", original: "missing")
    let source = LabelSource()
    let reader = ListTranslationNames { try await source.read($0) }
    let first = reader.request([a, a, missing])
    let second = reader.request([a, b])
    let nextCatalog = ListTranslationNames { _ in [a: "新词"] }
    let newer = nextCatalog.request([a])
    #expect(reader.id != nextCatalog.id)
    let values = await first.value
    #expect(await second.value == values)
    #expect(await newer.value == [a: "新词"])
    #expect(await source.batches == [[a, b, missing]])
    #expect(values == [a: "译文", b: "译文"])
    #expect(TagTranslationPresentation.text(original: "one", translated: values[a], mode: .both) == "译文（one）")
    #expect(TagTranslationPresentation.text(original: "one", translated: values[a], mode: .original) == "one")
    #expect(TagTranslationPresentation.text(original: "missing", translated: values[missing], mode: .translated) == "missing")
    #expect(await reader.request([b]).value.isEmpty)
    #expect(await reader.request([a]).value == [a: "译文"])
    #expect(await reader.request([]).value.isEmpty)
    #expect(await source.batches == [[a, b, missing], [b], [a]])
}
