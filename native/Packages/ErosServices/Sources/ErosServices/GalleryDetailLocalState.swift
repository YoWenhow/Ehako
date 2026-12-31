import Foundation
import Observation
import ErosCore
import ErosPersistence

/// The three local reads have different failure and retry boundaries. No website mutation is
/// involved, and only a confirmed absence of progress allows an implicit first-page start.
@MainActor @Observable public final class GalleryDetailLocalState {
    public enum Progress: Equatable, Sendable {
        case loading, none, saved(PageIndex), failed
    }

    public private(set) var progress: Progress = .loading
    public private(set) var favorite: Bool?
    private var favoriteRead: UUID?
    private var savingFavorite = false
    public var favoriteBusy: Bool { (favoriteRead != nil && favorite == nil) || savingFavorite }
    public private(set) var favoriteFailed = false
    public private(set) var pages: DownloadJobState?
    public private(set) var archives = ArchiveDownloadStatus()
    public private(set) var downloadsFailed = false

    private let galleryID: GalleryID
    private let scope: SessionScope
    private let sessions: SessionGuard
    private let database: SQLiteDatabase
    private var progressRequest = UUID()
    private var downloadRequest = UUID()

    public init(galleryID: GalleryID, scope: SessionScope, database: SQLiteDatabase, sessions: any SessionProvider) {
        self.galleryID = galleryID
        self.scope = scope
        self.database = database
        self.sessions = SessionGuard(provider: sessions)
    }

    public func observeProgress() async {
        guard !Task.isCancelled else { return }
        let ticket = UUID()
        progressRequest = ticket
        if progress == .failed { progress = .loading }
        let updates = await database.watchAccountProgress(galleryID: galleryID, account: scope.storage.accountID)
        for await _ in updates {
            guard !Task.isCancelled, ticket == progressRequest else { return }
            do {
                let value = try await database.accountProgress(galleryID: galleryID, account: scope.storage.accountID)
                try await sessions.check(scope)
                guard !Task.isCancelled, ticket == progressRequest else { return }
                let updated: Progress = value.map { .saved($0.index) } ?? .none
                if updated != progress { progress = updated }
            } catch {
                guard !Task.isCancelled, ticket == progressRequest else { return }
                progress = .failed
                return
            }
        }
        if !Task.isCancelled, ticket == progressRequest { progress = .failed }
    }

    public func observeDownloads() async {
        guard !Task.isCancelled else { return }
        let ticket = UUID()
        downloadRequest = ticket
        let account = scope.storage.accountID
        let watch = await database.watchGalleryDownloads(account: account, galleryIDs: [galleryID])
        for await _ in watch.updates {
            guard !Task.isCancelled, ticket == downloadRequest else { break }
            _ = await database.takeGalleryDownloadChanges(watch)
            do {
                let value = try await database.galleryDetailDownloadStates(galleryID: galleryID, account: account)
                try await sessions.check(scope)
                guard !Task.isCancelled, ticket == downloadRequest else { break }
                if pages != value.pages { pages = value.pages }
                if archives != value.archives { archives = value.archives }
                if downloadsFailed { downloadsFailed = false }
            } catch { break }
        }
        await database.stopGalleryDownloadWatch(watch)
        if !Task.isCancelled, ticket == downloadRequest {
            pages = nil
            archives = ArchiveDownloadStatus()
            downloadsFailed = true
        }
    }

    public func loadFavorite() async {
        guard !Task.isCancelled, !savingFavorite else { return }
        // A replacement appearance can start before the cancelled read has unwound.
        let request = UUID()
        favoriteRead = request
        favoriteFailed = false
        defer { if favoriteRead == request { favoriteRead = nil } }
        do {
            let value = try await database.hasAccountFavorite(galleryID: galleryID, account: scope.storage.accountID)
            try await sessions.check(scope)
            guard favoriteRead == request, !Task.isCancelled else { return }
            if favorite != value { favorite = value }
        } catch {
            guard favoriteRead == request, !Task.isCancelled else { return }
            favorite = nil
            favoriteFailed = !Task.isCancelled
        }
    }

    public func setFavorite(_ summary: GallerySummary, saved: Bool) async {
        guard summary.reference.key.galleryID == galleryID, favorite == !saved, !favoriteBusy else { return }
        let rechecking = favoriteRead != nil
        favoriteRead = nil
        savingFavorite = true
        defer { savingFavorite = false }
        do {
            try await sessions.check(scope)
            if rechecking {
                let actual = try await database.hasAccountFavorite(galleryID:galleryID, account:scope.storage.accountID)
                try await sessions.check(scope)
                guard actual != saved else { favorite = actual; return }
            }
            if saved {
                try summary.reference.validate(scope: scope)
                try await database.saveAccountFavorite(LocalFavorite(scope: scope.storage, summary: summary, savedAt: Date()))
            } else {
                try await database.removeAccountFavorite(galleryID: galleryID, account: scope.storage.accountID)
            }
            try await sessions.check(scope)
            let value = try await database.hasAccountFavorite(galleryID: galleryID, account: scope.storage.accountID)
            try await sessions.check(scope)
            favorite = value
            favoriteFailed = value != saved
            AppLog.shared.scheduleOperation(area: "favorites", phase: saved ? "addLocal" : "removeLocal",
                outcome: value == saved ? .succeeded : .unknown(.init("FAVORITE_CHANGED")))
        } catch {
            favorite = nil
            favoriteFailed = true
            AppLog.shared.scheduleOperation(area: "favorites", phase: saved ? "addLocal" : "removeLocal", outcome: .ended(with: error))
        }
    }
}
