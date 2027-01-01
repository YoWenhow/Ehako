import Foundation
import ErosCore

public struct ReaderPrefetchPresentation: Equatable, Sendable {
    public enum Layout: Equatable, Sendable { case single, spread, continuous }
    public let source: UUID
    public let layout: Layout

    public init(source: UUID, layout: Layout) {
        self.source = source
        self.layout = layout
    }
}

public struct ReaderPrefetchViewport: Equatable, Sendable {
    public let pages: [Int]
    public let ready: Bool

    public init(pages: [Int], ready: Bool) {
        self.pages = pages
        self.ready = ready
    }
}

/// Owns speculative subscriptions for one presented reader.
@MainActor public final class ReaderPrefetchSession {
    public enum Work: Sendable {
        case file
        case image
        case cachedImage
    }
    public enum ImageStage: Sendable { case transferring, decoding }
    public typealias LoadPage = @MainActor @Sendable (PageIndex, Work) async -> Bool

    private struct Flight {
        let presentation: ReaderPrefetchPresentation
        let task: Task<Void, Never>
    }

    private var presentation: ReaderPrefetchPresentation?
    private var viewport: ReaderPrefetchViewport?
    private var loadPage: LoadPage?
    private var pageCount = 0
    private var limit: Int
    private var active = false
    private var memoryWarningPages: [Int]?
    private var finished: Set<Int> = []
    private var pausedWindow = false
    private var flights: [Int: Flight] = [:]
    private var prepared: Set<Int> = []
    private var online = false
    private var imageStage: ImageStage?

    public init(limit: Int = AppPreferences().readerPrefetchPages) {
        self.limit = AppPreferences.readerPrefetchPageRange.contains(limit) ? limit : 0
    }

    public var visiblePages: [Int] { viewport?.pages ?? [] }
    var isPrefetching: Bool { !flights.isEmpty }

    public func present(_ value: ReaderPrefetchPresentation) {
        guard presentation != value else { return }
        resetViewport()
        presentation = value
    }

    public func report(_ value: ReaderPrefetchViewport, pageCount: Int,
                       for expected: ReaderPrefetchPresentation, online: Bool, load: @escaping LoadPage) {
        guard presentation == expected else { return }
        guard viewport != value || self.pageCount != pageCount || self.online != online else { return }
        self.online = online
        // A page being handed to the foreground already owns a slot.
        // Keep the other one moving even if its bitmap is not ready yet.
        imageStage = online && expected.layout == .single && !value.ready && value.pages.count == 1
            && flights[value.pages[0]]?.presentation == expected ? .transferring : nil
        viewport = value
        self.pageCount = pageCount
        loadPage = load
        if !value.pages.isEmpty, value.pages != memoryWarningPages { memoryWarningPages = nil }
        refreshWindow()
    }

    /// Reserve one slot for the validated foreground transfer. Its bytes
    /// release that slot before decoding, without marking the page displayed.
    public func advanceImage(_ page: PageIndex, to stage: ImageStage, for expected: ReaderPrefetchPresentation) {
        guard !Task.isCancelled, active, online, presentation == expected, expected.layout == .single,
              let viewport, !viewport.ready, viewport.pages == [page.value] else { return }
        imageStage = stage
        reconcile()
    }

    public func setLimit(_ value: Int) {
        guard AppPreferences.readerPrefetchPageRange.contains(value), value != limit else { return }
        limit = value
        refreshWindow()
    }

    public func setActive(_ value: Bool) {
        guard value != active else { return }
        active = value
        if !value { imageStage = nil }
        if !value, let viewport { self.viewport = ReaderPrefetchViewport(pages: viewport.pages, ready: false) }
        pausedWindow = false
        reconcile()
    }

    /// An incoming display can reuse the bitmap being prepared for this page.
    public func waitForPrefetch(of page: PageIndex) async {
        guard let flight = flights[page.value], flight.presentation == presentation else { return }
        await flight.task.value
    }

    public func cancelPrefetch(of page: PageIndex) {
        guard let flight = flights[page.value], flight.presentation == presentation else { return }
        flight.task.cancel()
    }

    public func handleMemoryWarning() {
        memoryWarningPages = visiblePages
        reconcile()
    }

    public func close() {
        active = false
        presentation = nil
        resetViewport()
    }

    private var window: [Int] {
        ReaderPrefetchWindow.pages(after: visiblePages, pageCount: pageCount, limit: limit)
    }

    private func resetViewport() {
        viewport = nil
        loadPage = nil
        pageCount = 0
        finished.removeAll()
        prepared.removeAll()
        imageStage = nil
        pausedWindow = false
        memoryWarningPages = nil
        for flight in flights.values { flight.task.cancel() }
    }

    private func refreshWindow() {
        finished.formIntersection(window)
        prepared.formIntersection(finished)
        pausedWindow = false
        reconcile()
    }

    private func reconcile() {
        guard active, limit > 0, memoryWarningPages == nil,
              let presentation, let viewport, let loadPage else {
            for flight in flights.values { flight.task.cancel() }
            return
        }
        let pages = window
        let available = viewport.ready || imageStage == .decoding
        for (page, flight) in flights {
            // Preserve the handoff to a new foreground consumer, including
            // brief not-ready reports while validating a memory hit.
            let handingOff = !available && viewport.pages.contains(page)
            if flight.presentation != presentation || (!pages.contains(page) && !handingOff) {
                flight.task.cancel()
            }
        }
        guard !pausedWindow, available || imageStage == .transferring else { return }
        let capacity = online ? 2 : 1
        let neighbors = pages.prefix(online && presentation.layout != .continuous ? 2 : 0)
        for (distance, value) in pages.enumerated() {
            guard flights.count < capacity, available || distance == 0 else { break }
            // Further downloads must not split bandwidth with a turning page.
            let near = distance < neighbors.count
            if !near && !prepared.isSuperset(of: neighbors) { break }
            guard flights[value] == nil, let page = try? PageIndex(value) else { continue }
            let work: Work
            if finished.contains(value) {
                // A file warmed several pages ahead may now be a neighbor.
                // Promote from disk only. Eviction must not trigger a second GET.
                guard near, !prepared.contains(value) else { continue }
                work = .cachedImage
            } else {
                work = near ? .image : .file
            }
            let task = Task(priority: .utility) { [weak self] in
                let completed = Task.isCancelled ? false : await loadPage(page, work)
                self?.finish(page: value, presentation: presentation, work: work, completed: completed)
            }
            flights[value] = Flight(presentation: presentation, task: task)
        }
    }

    private func finish(page: Int, presentation expected: ReaderPrefetchPresentation, work: Work, completed: Bool) {
        flights[page] = nil
        if !Task.isCancelled, presentation == expected, window.contains(page) {
            if completed {
                finished.insert(page)
                if work != .file { prepared.insert(page) }
            } else {
                pausedWindow = true
            }
        }
        reconcile()
    }
}
