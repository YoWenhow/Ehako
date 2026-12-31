import Foundation
import ErosCore

@MainActor public final class SearchHistoryStore {
    private let defaults:UserDefaults
    public init(defaults:UserDefaults = .standard) { self.defaults=defaults }
    private func key(_ account: AccountID) -> String { "native.search.history.v2." + account.value.uuidString }
    private func legacyKeys(_ scope: StorageScope) -> [String] {
        let prefix = "native.search.history.v1." + scope.accountID.value.uuidString + "."
        return [scope.site, scope.site == .eh ? .ex : .eh].map { prefix + $0.rawValue }
    }
    public func load(scope: StorageScope, migrateLegacy: Bool = true) -> [String] {
        let key = key(scope.accountID)
        if let saved = defaults.stringArray(forKey: key) { return Array(saved.prefix(50)) }
        let old = legacyKeys(scope).flatMap { defaults.stringArray(forKey:$0) ?? [] }
        var seen = Set<String>()
        let merged = Array(old.filter { seen.insert($0).inserted }.prefix(50))
        if migrateLegacy { defaults.set(merged, forKey: key) }
        return merged
    }
    public func record(_ terms:String,scope:StorageScope) {
        let value=terms.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty,value.count<=4096 else { return }
        defaults.set(Array(([value]+load(scope:scope).filter{$0 != value}).prefix(50)),forKey:key(scope.accountID))
    }
    public func remove(_ terms: String, scope: StorageScope) {
        defaults.set(load(scope:scope, migrateLegacy:false).filter { $0 != terms }, forKey:key(scope.accountID))
        for old in legacyKeys(scope) {
            if let words = defaults.stringArray(forKey:old), words.contains(terms) {
                defaults.set(words.filter { $0 != terms }, forKey:old)
            }
        }
    }
    public func clear(scope: StorageScope) {
        defaults.set([String](), forKey:key(scope.accountID))
        for old in legacyKeys(scope) { defaults.removeObject(forKey:old) }
    }
}
