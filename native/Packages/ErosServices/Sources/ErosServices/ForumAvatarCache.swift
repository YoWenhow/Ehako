import Foundation
import ErosCore

/// The browser and account row share the existing per-profile thumbnail files.
/// The current request owns both the disk lookup and the fallback, independently of row lifetime.
public actor ForumAvatarCache {
    private struct Entry: Codable {
        let source: URL
        let png: Data
    }

    private let directory: URL
    private let decodable: @Sendable (Data) -> Bool
    private let maximumBytes = 64 * 1024
    private var flight: (scope: SessionScope, profile: ProfileID, source: URL, task: Task<Data?, Never>)?

    public init(applicationSupport: URL, decodable: @escaping @Sendable (Data) -> Bool) {
        directory = applicationSupport.appendingPathComponent("ForumAvatars", isDirectory: true)
        self.decodable = decodable
    }

    public func cancel() {
        flight?.task.cancel()
        flight = nil
    }

    public func thumbnail(for profile: ProfileRecord, scope: SessionScope,
                          fetch: @escaping @Sendable (URL) async -> Data?) async -> Data? {
        guard !Task.isCancelled, profile.accountID == scope.storage.accountID,
              let source = profile.avatarURL else { return nil }
        let task: Task<Data?, Never>
        if let flight, flight.scope == scope, flight.profile == profile.id, flight.source == source {
            task = flight.task
        } else {
            cancel()
            task = Task {
                guard !Task.isCancelled else { return nil }
                if let data = read(profile.id, source: source) { return data }
                guard let png = await fetch(source), !Task.isCancelled, decodable(png) else { return nil }
                // An oversized, valid thumbnail can still be displayed for this request.
                if png.count <= maximumBytes { write(png, profile: profile.id, source: source) }
                return png
            }
            flight = (scope, profile.id, source, task)
        }
        let data = await task.value
        if flight?.task == task { flight = nil }
        return Task.isCancelled || task.isCancelled ? nil : data
    }

    public func save(_ png: Data, profile: ProfileRecord) {
        guard !Task.isCancelled, let source = profile.avatarURL, png.count <= maximumBytes, decodable(png) else { return }
        write(png, profile: profile.id, source: source)
    }

    private func file(_ profile: ProfileID) -> URL {
        directory.appendingPathComponent(profile.value.uuidString + ".plist")
    }

    private func read(_ profile: ProfileID, source: URL) -> Data? {
        let location = file(profile)
        guard let info = try? location.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              info.isRegularFile == true, let bytes = info.fileSize, bytes <= maximumBytes + 1024,
              let data = try? Data(contentsOf: location),
              let entry = try? PropertyListDecoder().decode(Entry.self, from: data),
              entry.source == source, entry.png.count <= maximumBytes, decodable(entry.png) else { return nil }
        return entry.png
    }

    private func write(_ png: Data, profile: ProfileID, source: URL) {
        do {
            let data = try PropertyListEncoder().encode(Entry(source: source, png: png))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: file(profile), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // An unavailable cache does not invalidate the thumbnail from the current request.
        }
    }
}
