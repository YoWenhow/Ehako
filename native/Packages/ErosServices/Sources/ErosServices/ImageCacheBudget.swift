import Foundation

/// One aggregate disk budget across reader and thumbnail roots. Zero is unlimited.
public actor ImageCacheBudget {
    public static let shared = ImageCacheBudget()
    // A directory can gain its trailing slash between configuration and the first write.
    private var rootPaths: [String] = []
    private var pending: Task<Void, Never>?
    private(set) var scans = 0
    private(set) var sorts = 0
    private var limit = 0
    private var lastTrim = Date.distantPast
    public init() {}
    public func configure(roots: [URL], mebibytes: Int) throws {
        let normalized = roots.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        let bytes = max(0, mebibytes) * 1024 * 1024
        guard rootPaths != normalized || limit != bytes else { return }
        pending?.cancel(); pending = nil
        rootPaths = normalized
        limit = bytes
        try trim()
    }
    public func trimIfManaged(root: URL, afterWrite: Bool = true) throws -> Bool {
        guard rootPaths.contains(root.standardizedFileURL.resolvingSymlinksInPath().path) else { return false }
        guard afterWrite, limit > 0 else { return true }
        if Date().timeIntervalSince(lastTrim) >= 1 {
            pending?.cancel(); pending = nil
            try trim()
        }
        else if pending == nil, limit > 0 {
            pending = Task {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard !Task.isCancelled else { return }
                pending = nil
                try? trim()
            }
        }
        return true
    }
    private func trim() throws {
        lastTrim = Date()
        guard limit > 0 else { return }
        scans += 1
        var files: [(URL, Int, Date)] = []
        for path in rootPaths {
            let root = URL(fileURLWithPath: path, isDirectory: true)
            guard root.resolvingSymlinksInPath().path == path,
                  let iterator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey,.contentModificationDateKey]) else { continue }
            for case let file as URL in iterator {
                guard let info = try? file.resourceValues(forKeys: [.isSymbolicLinkKey,.isRegularFileKey,.fileSizeKey,.contentModificationDateKey]) else { continue }
                if info.isSymbolicLink == true { iterator.skipDescendants(); continue }
                if info.isRegularFile == true { files.append((file,info.fileSize ?? 0,info.contentModificationDate ?? .distantPast)) }
            }
        }
        var total = files.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        sorts += 1
        for file in files.sorted(by: { $0.2 < $1.2 }) where total > limit {
            if (try? FileManager.default.removeItem(at: file.0)) != nil { total -= file.1 }
        }
    }
}
