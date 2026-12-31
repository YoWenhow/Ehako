import SwiftUI
import ErosCore
import ErosServices

enum ReaderRoute: Hashable {
    enum OnlineTarget: Hashable {
        case page(PageIndex)
        case history
        case detail(OnlineResumePolicy)
    }

    case online(GalleryReference, OnlineTarget, SessionScope, webtoonHint: Bool? = nil)
    case download(UUID, PageIndex?, SessionScope)

    var scope: SessionScope {
        switch self {
        case .online(_, _, let scope, _), .download(_, _, let scope): scope
        }
    }
}

struct ReaderPresentation: Identifiable {
    let id = UUID()
    let route: ReaderRoute
}

private struct OpenReaderKey: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (ReaderRoute) -> Void = { _ in }
}

extension EnvironmentValues {
    var openReader: @MainActor @Sendable (ReaderRoute) -> Void {
        get { self[OpenReaderKey.self] }
        set { self[OpenReaderKey.self] = newValue }
    }
}

struct ReaderPresentationView: View {
    let route: ReaderRoute
    @ObservedObject var model: OnlineLibraryModel
    let context: LinkBrowseContext?

    @ViewBuilder var body: some View {
        switch route {
        case let .online(reference, target, scope, webtoonHint):
            if model.canRequestNetwork, (context?.scope ?? model.state?.scope) == scope,
               let services = context?.services ?? model.services,
               let pipeline = context?.pipeline ?? model.readerPipeline {
                onlineReader(reference, target: target, scope: scope, webtoonHint: webtoonHint,
                    services: services, pipeline: pipeline)
            } else {
                unavailable
            }
        case let .download(id, index, scope):
            if model.canOpenLocalLibrary, model.state?.scope == scope,
               let services = model.services, let coordinator = model.downloads {
                DownloadResumeView(id: id, coordinator: coordinator, database: services.database,
                    sessions: services.sessions, scope: scope, requestedIndex: index)
            } else {
                unavailable
            }
        }
    }

    @ViewBuilder private func onlineReader(_ reference: GalleryReference, target: ReaderRoute.OnlineTarget, scope: SessionScope,
                                            webtoonHint: Bool?, services: AppContainer, pipeline: ImagePipeline) -> some View {
        let previews = context?.previews ?? model.previews
        switch target {
        case .page(let index):
            OnlineReaderView(services: services, pipeline: pipeline, previews: previews, reference: reference,
                index: index, scope: scope, downloads: context == nil ? model.downloads : nil, webtoonHint: webtoonHint)
        case .history:
            OnlineResumeView(services: services, pipeline: pipeline, previews: previews, reference: reference, scope: scope,
                webtoonHint: webtoonHint, policy: .required)
        case .detail(let policy):
            let online = OnlineResumeView(services: services, pipeline: pipeline, previews: previews, reference: reference,
                scope: scope, webtoonHint: webtoonHint, policy: policy)
            if model.canOpenLocalLibrary, let localScope = model.state?.scope,
               localScope.storage.accountID == scope.storage.accountID,
               let localServices = model.services, let coordinator = model.downloads {
                let local = ReaderVariantContext(coordinator: coordinator, database: localServices.database,
                    sessions: localServices.sessions, scope: localScope, gallery: reference.key.galleryID)
                DetailReaderPresentation(local: local) { online }
            } else {
                online
            }
        }
    }

    private var unavailable: some View {
        ReaderPresentationStatus {
            NativeStateView(title: "暂时无法阅读", message: "请关闭阅读页并检查当前会话。", symbol: "book.closed")
        }
    }
}

private struct DetailReaderPresentation<Online: View>: View {
    private enum Source {
        case checking, download(UUID), online
    }

    let local: ReaderVariantContext
    @ViewBuilder let online: () -> Online
    @State private var source = Source.checking

    var body: some View {
        Group {
            switch source {
            case .checking:
                ReaderPresentationStatus { ProgressView("正在查找本机下载…") }
            case .download(let id):
                DownloadResumeView(id: id, coordinator: local.coordinator, database: local.database,
                    sessions: local.sessions, scope: local.scope, requestedIndex: nil)
            case .online:
                online()
            }
        }
        .task {
            guard case .checking = source else { return }
            do {
                let loader = DownloadResumeLoader(coordinator: local.coordinator, database: local.database, sessions: local.sessions)
                let job = try await loader.preferredDownload(galleryID: local.gallery, scope: local.scope)
                try Task.checkCancellation()
                source = job.map(Source.download) ?? .online
            } catch is CancellationError {
                return
            } catch {
                guard (try? await local.sessions.current().scope) == local.scope, !Task.isCancelled else { return }
                source = .online
            }
        }
    }
}

struct ReaderCancelButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 48, height: 48)
        }
        .buttonStyle(.plain)
        .accessibleGlass(in: Circle())
        .accessibilityLabel("取消阅读")
    }
}

struct ReaderPresentationStatus<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(uiColor: .systemBackground).ignoresSafeArea())
            .overlay(alignment: .topLeading) {
                ReaderCancelButton { dismiss() }.padding(.leading, 16).padding(.top, 6)
            }
            .accessibilityAction(.escape) { dismiss() }
    }
}
