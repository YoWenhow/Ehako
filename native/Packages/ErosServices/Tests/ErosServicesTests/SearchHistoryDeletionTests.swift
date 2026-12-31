import Foundation
import XCTest
import ErosCore
import ErosServices

@MainActor final class SearchHistoryDeletionTests: XCTestCase {
    func testBothLegacyArraysIncludingTheirTails() async throws {
        for existing: [String]? in [nil, [], ["target","keep"]] {
            let suite = UUID().uuidString
            let prefs = try XCTUnwrap(UserDefaults(suiteName:suite))
            defer { prefs.removePersistentDomain(forName:suite) }
            let owner = AccountID(UUID())
            let scope = StorageScope(accountID:owner, site:.eh)
            let prefix = "native.search.history.v1." + owner.value.uuidString + "."
            let keys = [prefix + Site.eh.rawValue, prefix + Site.ex.rawValue]
            let v2 = "native.search.history.v2." + owner.value.uuidString
            let other = "native.search.history.v1." + UUID().uuidString + "." + Site.ex.rawValue
            let rest = (0..<60).map(String.init)
            for key in keys + [other] { prefs.set(["target"] + rest + ["target"], forKey:key) }
            prefs.set(existing, forKey:v2)
            let store = SearchHistoryStore(defaults:prefs)
            _ = store.load(scope:scope, migrateLegacy:false)
            XCTAssertEqual(prefs.stringArray(forKey:v2), existing)
            store.remove("target", scope:scope)
            for key in keys { XCTAssertEqual(prefs.stringArray(forKey:key), rest) }
            store.clear(scope:scope)
            for key in keys { XCTAssertNil(prefs.object(forKey:key)) }
            XCTAssertEqual(prefs.stringArray(forKey:v2), [])
            XCTAssertEqual(prefs.stringArray(forKey:other)?.count, 62)
        }
    }
}
