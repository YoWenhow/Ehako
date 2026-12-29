import Foundation
import Observation
import ErosCore
import ErosPersistence

/// The saved scope freezes membership and order. Each book still owns its
/// conversion journal and must pass the coordinator's live membership check.
@MainActor @Observable public final class DownloadConversionBatch {
    public struct Row: Identifiable {
        public let item: DownloadLibraryItem
        public let preview: DownloadConversionPreview?
        public var id: UUID { item.jobID }

        var needsRetry: Bool { item.state == .completed && preview?.busy != false }

        public func skip(_ packing: Bool) -> String? {
            guard item.state == .completed else { return "未完成" }
            guard let preview else { return "暂时无法核对，稍后可重试" }
            if preview.busy { return "占用中，稍后可重试" }
            if let pending = preview.pending { return pending == packing ? nil : "需先完成上次转换" }
            return preview.packed == packing ? "已是目标格式" : nil
        }
    }

    private struct Saved: Codable {
        let jobs: [UUID]
        let packing: Bool
        // Older values used a second defaults key. New values contain only outstanding jobs.
        let next: Int?
    }

    private let defaults: UserDefaults
    private let key: String
    private let scope: SessionScope
    private let target: DownloadLibraryTarget?
    private let item: UUID?
    public var packing = true
    public private(set) var rows: [Row] = []
    public private(set) var pending: Set<UUID>?
    public private(set) var removed = 0
    public private(set) var completed = 0
    public private(set) var failed = 0
    public private(set) var current: UUID?
    public private(set) var progress: [UUID: String] = [:]
    public private(set) var message: String?
    public private(set) var loading = true
    public private(set) var needsRecheck = false

    public init(scope: SessionScope, target: DownloadLibraryTarget?, item: UUID?, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.scope = scope
        self.target = target
        self.item = item
        let suffix = item?.uuidString ?? target?.storageKey ?? "missing"
        key = "download.convert.\(scope.storage.accountID.value.uuidString).\(suffix)"
    }

    public var eligible: [Row] {
        rows.filter { progress[$0.id] == nil && $0.skip(packing) == nil && pending?.contains($0.id) != false }
    }

    public func load(database: SQLiteDatabase, coordinator: DownloadCoordinator) async {
        await load(items: {
            if let item {
                return try await database.downloadLibraryItem(jobID: item, account: scope.storage.accountID).map { [$0] } ?? []
            }
            guard let target, target != .unfinished else { throw AppError.invalidInput }
            return try await database.listItems(target: target, account: scope.storage.accountID)
        }, preview: { try await coordinator.conversionPreview($0, scope: scope) },
           check: { try await coordinator.checkConversionScope(scope) })
    }

    func load(items: () async throws -> [DownloadLibraryItem],
              preview: (DownloadLibraryItem) async throws -> DownloadConversionPreview,
              check: () async throws -> Void) async {
        guard current == nil else { return }
        loading = true
        defer { loading = false }
        do {
            try await check()
            let saved = try defaults.data(forKey: key).map { try JSONDecoder().decode(Saved.self, from: $0) }
            let all = try await items()
            var ordered = all
            var missing = 0
            if let saved {
                let next = saved.next ?? defaults.integer(forKey: key + ".next")
                guard (0...saved.jobs.count).contains(next) else { throw AppError.invalidInput }
                let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.jobID, $0) })
                let remaining = saved.jobs.dropFirst(next)
                ordered = remaining.compactMap { byID[$0] }
                missing = remaining.count - ordered.count
            }
            var result: [Row] = []
            for item in ordered {
                try Task.checkCancellation()
                guard item.owner == scope.storage.accountID else { throw AppError.staleSession }
                var value: DownloadConversionPreview?
                if item.state == .completed {
                    do { value = try await preview(item) }
                    catch is CancellationError { throw CancellationError() }
                    catch AppError.staleSession { throw AppError.staleSession }
                    catch { value = nil }
                }
                result.append(Row(item: item, preview: value))
            }
            try await check()
            try Task.checkCancellation()
            rows = result
            removed = missing
            progress = [:]
            completed = 0
            failed = 0
            message = item != nil && all.isEmpty ? "下载已移除。" : nil
            needsRecheck = rows.contains(where: \.needsRetry)
            if let saved {
                packing = saved.packing
                pending = Set(rows.filter { $0.needsRetry || $0.skip(packing) == nil }.map(\.id))
                if pending?.isEmpty == true { try checkpoint() }
            } else {
                pending = nil
                if item != nil, let first = result.first?.preview { packing = first.pending ?? !first.packed }
            }
        } catch {
            rows = []
            needsRecheck = true
            message = "下载范围暂时无法核对，已保留上次清单。"
        }
    }

    private func checkpoint() throws {
        guard let pending else { return }
        if pending.isEmpty {
            defaults.removeObject(forKey: key)
            self.pending = nil
        } else {
            let jobs = rows.compactMap { pending.contains($0.id) ? $0.id : nil }
            let data = try JSONEncoder().encode(Saved(jobs: jobs, packing: packing, next: 0))
            defaults.set(data, forKey: key)
        }
        defaults.removeObject(forKey: key + ".next")
    }

    public func run(coordinator: DownloadCoordinator) async {
        await run { item, packing in
            try await coordinator.convert(id: item.jobID, scope: scope, toCBZ: packing, membership: item.membershipRevision)
        }
    }

    func run(_ convert: (DownloadLibraryItem, Bool) async throws -> Void) async {
        let batch = eligible
        guard current == nil, !loading, !batch.isEmpty else { return }
        if pending == nil { pending = Set(batch.map(\.id)) }
        message = nil
        defer { current = nil }
        do {
            try checkpoint()
            for row in batch {
                guard !Task.isCancelled else { break }
                current = row.id
                do {
                    try await convert(row.item, packing)
                    progress[row.id] = "已转换并校验"
                    completed += 1
                } catch is CancellationError { break }
                catch AppError.staleSession { message = "账号或下载已变化，转换已停止。"; needsRecheck = true; break }
                catch {
                    if Task.isCancelled { break }
                    if error as? DownloadConversionIssue == .space || (error as NSError).code == NSFileWriteOutOfSpaceError {
                        message = "可用空间不足，释放空间后可继续。"
                        break
                    }
                    switch error as? DownloadConversionIssue {
                    case .busy:
                        progress[row.id] = "占用中，稍后可重试"
                        needsRecheck = true
                        continue
                    case .sameFormat: progress[row.id] = "已是目标格式"
                    case .changed: progress[row.id] = "任务或文件已变化，已保留文件"
                    case .otherDirection: progress[row.id] = "需先完成上次转换"
                    default: progress[row.id] = "缺页、文件损坏或无法安全转换，已保留原件"
                    }
                    failed += 1
                }
                pending?.remove(row.id)
                try checkpoint()
            }
        } catch {
            message = "转换清单无法保存，请重新核对。"
            needsRecheck = true
        }
    }
}
