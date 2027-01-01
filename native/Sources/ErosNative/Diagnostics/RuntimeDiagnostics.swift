import ErosCore
import Foundation
import SwiftUI
import Synchronization

/// The input queue serializes state boundaries with operation callbacks before any asynchronous work.
final class TraceInbox: Sendable {
    static let shared = TraceInbox()
    enum Input: Sendable {
        case event(TracePoint, Int)
        case life(TraceAction, locked: Bool, allowed: Bool)
        case reset
    }
    private struct Buffer {
        var accepted = 0
        var dropped = 0
        var enabled = false
    }
    private let buffer = Mutex(Buffer())
    let pipe = AsyncStream<Input>.makeStream()

    func enable(_ value: Bool) {
        buffer.withLock { $0.enabled = value }
        OperationObservation.install(value ? observe : nil)
    }
    func boundary(_ value: Input) {
        buffer.withLock { _ in _ = pipe.continuation.yield(value) }
    }
    func event(_ page: TracePage, _ action: TraceAction, _ operation: TraceOperation? = nil,
               duration: TimeInterval? = nil) {
        buffer.withLock { state in
            guard state.enabled else { return }
            guard state.accepted < 256 else { state.dropped += 1; return }
            let stamp = TracePoint(time:Date(),page:page,action:action,operation:operation,bin:duration.map(TraceBin.init))
            pipe.continuation.yield(.event(stamp,state.dropped))
            state.accepted += 1
            state.dropped = 0
        }
    }
    func consume(_ vault: DiagnosticStore) async {
        await vault.start()
        for await input in pipe.stream {
            switch input {
            case .event(let point,let dropped):
                buffer.withLock { $0.accepted -= 1 }
                await vault.record(point,dropped:dropped)
            case .life(let phase,let locked,let allowed):
                await vault.lifecycle(phase,locked:locked,allowed:allowed)
            case .reset:
                await vault.scopeChanged()
            }
        }
    }
    private func observe(_ signal: OperationObservation.Signal) {
        switch signal {
        case .request(let write): event(.network,write ? .requestWrite : .requestGet,.request)
        case .cacheFailure: event(.reader,.cacheFailure,.cache)
        case .cacheRefetch: event(.reader,.retry,.cache)
        case .draftConflict: event(.comments,.draftConflict)
        case .refreshFailure: event(.history,.refreshFailure)
        case .firstPageRead(let repeated): event(.favorites,repeated ? .repeatedRead : .started,.read)
        case .terminal(let area,let phase,let outcome):
            let page: TracePage = switch String(describing:area) {
            case "comments": .comments
            case "detail","siteWrite": .detail
            case "archive","downloadGalleryInfo","pageDownload": .downloads
            case "favorites": .favorites
            case "history": .history
            case "browseSearch": .search
            case "reader": .reader
            case "settings","siteSettings","myTags": .settings
            default: .other
            }
            let operation: TraceOperation = switch String(describing:phase) {
            case "load","loadLocal","loadWebsite","paginate","preview": .load
            case "save","saveWebsite","saveProgress","remove","removeWebsite","editTag","clear": .write
            case "publish","create","submit","vote","post": .submit
            case "enqueue","transfer","commitPages": .download
            default: .other
            }
            let action: TraceAction = switch outcome {
            case .succeeded: .succeeded
            case .cancelled: .cancelled
            case .recovered: .recovered
            case .failed: .failed
            case .unknown: .unknown
            }
            event(page,action,operation)
        }
    }
}

@MainActor final class RuntimeDiagnostics: ObservableObject {
    static let shared = RuntimeDiagnostics()
    @Published private(set) var status = DiagnosticStatus()
    let vault: DiagnosticStore

    private init() {
        let info = Bundle.main
        let version = info.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? ""
        let number = Int(info.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "") ?? 0
        let changes = AsyncStream<DiagnosticStatus>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let store = DiagnosticStore(build: TraceBuild(version:version,build:number),
            update:{ changes.continuation.yield($0) })
        vault = store
        Task {
            for await next in changes.stream {
                TraceInbox.shared.enable(next.previewEpoch != nil)
                status = next
            }
        }
        Task.detached(priority:.utility) { await TraceInbox.shared.consume(store) }
    }
}

struct DiagnosticGate: Equatable {
    let phase: ScenePhase
    let locked: Bool
    let allowed: Bool
    func apply() {
        let action: TraceAction = phase == .active ? .active : phase == .background ? .background : .inactive
        TraceInbox.shared.boundary(.life(action,locked:locked,allowed:allowed))
    }
}

/// Only a new, identified page can owe an appearance. Its network work is independent.
@MainActor final class RouteArrivalTrace {
    private var pending: (id: UUID, tab: Int, epoch: UUID, since: ContinuousClock.Instant)?
    private var timeout: Task<Void,Never>?

    func cancel(in tab: Int? = nil) {
        guard let pending, tab == nil || pending.tab == tab else { return }
        self.pending = nil
        timeout?.cancel()
        timeout = nil
    }

    func expect(_ route: OnlineRoute, previous: UUID?, tab: Int, navigation: NativeNavigationModel) {
        guard let id = route.tabPageID, tab == navigation.selectedTab, navigation.reader == nil,
              let epoch = RuntimeDiagnostics.shared.status.previewEpoch,
              UIApplication.shared.applicationState == .active else { return }
        let page = route.tracePage
        if id == previous {
            TraceInbox.shared.event(page,.duplicateCommand)
            return
        }
        TraceInbox.shared.event(page,.started)
        pending = (id, tab, epoch, .now)
        timeout = Task { [weak self, weak navigation] in
            do { try await Task.sleep(for:.seconds(2)) } catch { return }
            guard let self, self.pending?.id == id else { return }
            self.pending = nil
            self.timeout = nil
            guard let navigation, navigation.selectedTab == tab, navigation.reader == nil,
                  navigation.paths[tab].last?.tabPageID == id,
                  RuntimeDiagnostics.shared.status.previewEpoch == epoch,
                  UIApplication.shared.applicationState == .active,
                  !PrivacyController.shared.locked, !PrivacyController.shared.busy,
                  !LibraryTabActions.hasPresentedModal else { return }
            TraceInbox.shared.event(page,.missingStart)
        }
    }

    func appeared(_ route: OnlineRoute, tab: Int) {
        guard let pending, pending.tab == tab, route.tabPageID == pending.id else { return }
        cancel()
        guard RuntimeDiagnostics.shared.status.previewEpoch == pending.epoch else { return }
        let span = pending.since.duration(to:.now).components
        TraceInbox.shared.event(route.tracePage,.accepted,
            duration:Double(span.seconds) + Double(span.attoseconds) * 1e-18)
    }
}

extension OnlineRoute {
    var tracePage: TracePage {
        switch self {
        case .appLogs: .settings
        case .detail, .downloadDetail: .detail
        case .comments: .comments
        case .downloadFolder: .downloads
        case .favorites: .favorites
        case .history: .history
        case .searchResults: .search
        }
    }
}
