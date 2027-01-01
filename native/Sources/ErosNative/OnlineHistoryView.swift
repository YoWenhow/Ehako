import SwiftUI
import ErosCore
import ErosServices

extension EnvironmentValues {
    @Entry var isReaderPresented = false
}

struct OnlineHistoryView: View {
    let previews: PreviewImageLoader
    private let downloadLibrary: DownloadLibraryRepository
    @State private var galleryDownloads = GalleryDownloadListState()
    @Environment(\.openGallery) private var openGallery
    @Environment(\.openReader) private var openReader
    @Namespace private var detailNamespace
    @State private var history: HistoryViewModel
    @State private var query = ""
    private struct Search: Equatable { let text: String; let revision: UUID }
    @State private var confirmClear = false
    @State private var removing: GalleryID?
    @Environment(\.scenePhase) private var phase
    @Environment(\.isReaderPresented) private var readerPresented
    @Environment(\.galleryDownloadListsActive) private var tabActive
    @ObservedObject private var privacy = PrivacyController.shared
    @Environment(\.galleryTitleNetwork) private var titleNetwork
    @Bindable private var searchNavigation: NativeSearchPage.Navigation
    @FocusState private var searchFocused: Bool
    init(searchNavigation: NativeSearchPage.Navigation, services: AppContainer, scope: SessionScope, previews: PreviewImageLoader) {
        self.searchNavigation = searchNavigation
        self.previews = previews
        downloadLibrary = services.downloadLibrary
        _history = State(initialValue: HistoryViewModel(database: services.database, sessions: services.sessions,
            scope: scope, repository: services.galleries, metadataNetworkAvailable: nil))
    }
    @ObservedObject private var rules = LocalRulesCatalog.shared
    @State private var ruleFilter = GalleryRuleFilter<HistoryEntry> { $0.summary }
    var body: some View {
        let observeHistory = tabActive && phase == .active && !readerPresented && !privacy.locked
        // Restore the full list in the same update that hands the saved anchor back to the viewport.
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let searching = !term.isEmpty
        let account = history.scope.storage.accountID
        let activeRules = rules.snapshots[account]
        let results = history.results(for: term)
        let projection = ruleFilter.apply(activeRules == nil ? [] : results, rules: activeRules ?? [], account: account)
        let visibleItems = projection.visible
        let waiting = !history.hasLoaded || !history.searchComplete(term) || activeRules == nil
        let failed = history.error != nil || history.searchFailure != nil || rules.errors[account] != nil
        let empty = visibleItems.isEmpty && !waiting && !failed && !history.loading && !history.changing
        let rowStatuses = galleryDownloads.rowStatuses(scope: history.scope)
        GalleryCollectionList(source: history.scope, searching: searching) { presentation, viewport in
            LocalRuleListHeader(account: history.scope.storage.accountID)
            if galleryDownloads.isUnavailable(scope: history.scope) {
                GalleryDownloadStatusUnavailable(retry: galleryDownloads.retry).background(NativeMainScrollAnchor())
            }
            if history.error != nil {
                Section {
                    Text(history.failureMessage).background(NativeMainScrollAnchor())
                    Button {
                        Task { await history.load() }
                    } label: {
                        Text("重试").appAccentForeground()
                    }
                }
            }
            if history.searchFailure != nil, history.error == nil {
                Text("历史搜索失败，阅读记录已保留。").foregroundStyle(.secondary).background(NativeMainScrollAnchor())
                Button("重试搜索") { Task { await history.search(term) } }
            }
            if case let .mosaic(style, columns) = presentation, !visibleItems.isEmpty {
                GalleryMosaicLayout(style: style, columns: columns, items: visibleItems.map(\.summary), scope: history.scope, viewport: viewport) { range in
                    ForEach(visibleItems[range], id: \.summary.reference.key) { entry in
                        let scope = history.scope
                        let reference = entry.summary.reference
                        let source = DetailTransitionSource(item: .gallery(reference.key), namespace: detailNamespace)
                        let showDetail = {
                            openGallery(GalleryDetailRoute(reference: reference, scope: scope, source: source, summary: entry.summary))
                        }
                        let resume = { openReader(.online(reference, .history, scope, webtoonHint: entry.summary.knownWebtoon)) }
                        let remove: () -> Void = { removing = entry.id }
                        GalleryMosaicTile(summary: entry.summary, scope: scope, previews: previews, style: style,
                            source: source, downloadStatus: rowStatuses[entry.id],
                            accessibilityDetails: progressDescription(entry), loadsMissingTitles: false,
                            waitingForExternalTitle: history.isAwaitingMetadata(for: entry), openDetail: showDetail, openTitle: resume) {
                            Button("查看详情", systemImage: "info.circle", action: showDetail)
                            Button("继续阅读", systemImage: "book", action: resume)
                            Button("删除历史", systemImage: "trash", role: .destructive, action: remove)
                        }
                        .accessibilityAction(named: "继续阅读", resume)
                        .accessibilityAction(named: "删除历史", remove)
                        .modifier(VisibleHistoryMetadata(history: history, entry: entry))
                        .modifier(GalleryFeedScrollAnchor(viewport: viewport, key: entry.summary.reference.key, presentation: presentation))
                    }
                }
                .background(NativeMainScrollAnchor())
                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                .listRowSeparator(.hidden).listRowBackground(Color.clear)
                .id(GalleryCollectionRowID.artwork)
            } else {
                ForEach(visibleItems) { entry in
                    let scope = history.scope
                    let source = DetailTransitionSource(item: .gallery(entry.summary.reference.key), namespace: detailNamespace)
                    let showDetail = {
                        openGallery(GalleryDetailRoute(reference: entry.summary.reference, scope: scope,
                            source: source, summary: entry.summary))
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        CompactHistoryRow(entry: entry, waitingForTitle: history.isAwaitingMetadata(for: entry),
                            previews: previews, scope: history.scope,
                            downloadStatus: rowStatuses[entry.summary.reference.key.galleryID],
                            detailSource: source, openCover: showDetail,
                            openReader: { openReader(.online(entry.summary.reference, .history, scope, webtoonHint: entry.summary.knownWebtoon)) })
                        HStack {
                            Text(progressDescription(entry))
                            Spacer()
                            Text(entry.progress.updatedAt, style: .relative)
                        }.font(.caption2).foregroundStyle(.secondary)
                    }.modifier(GalleryListRowStyle(showsSeparator: entry.id != visibleItems.last?.id))
                    .background(NativeMainScrollAnchor())
                    .modifier(VisibleHistoryMetadata(history: history, entry: entry))
                    .modifier(GalleryFeedScrollAnchor(viewport: viewport, key: entry.summary.reference.key, presentation: .list))
                    .id(entry.summary.reference.key)
                    .background {
                        // Same background action pattern as downloads: gaps and progress continue reading.
                        Button { openReader(.online(entry.summary.reference, .history, scope, webtoonHint: entry.summary.knownWebtoon)) } label: {
                            Color.clear.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityHidden(true)
                    }
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                    .swipeActions(allowsFullSwipe: false) {
                        Button("删除", role: .destructive) { removing = entry.id }
                    }
                    .contextMenu {
                        Button("查看详情", systemImage: "info.circle", action: showDetail)
                        Button("删除历史", systemImage: "trash", role: .destructive) { removing = entry.id }
                    }
                }
            }
            if !history.metadataFailures.isEmpty {
                Button {
                    Task { await history.load() }
                } label: {
                    Text("部分标题或标签未能补齐，重试").appAccentForeground()
                }.font(.footnote)
            }
            if history.loading {
                GalleryListLoadingStatus(title: "正在读取历史…")
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
            }
        }
        .listStyle(.plain).scrollContentBackground(.hidden).background(Color(uiColor: .systemGroupedBackground))
        .overlay {
            if waiting && !failed && !history.loading && visibleItems.isEmpty {
                ProgressView().allowsHitTesting(false)
            } else if empty {
                Text(!results.isEmpty ? "阅读记录已全部被本地规则隐藏" : (history.items.isEmpty ? "还没有阅读记录" : "没有匹配的阅读记录"))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .observeGalleryDownloads(galleryDownloads, repository: downloadLibrary, scope: history.scope,
            galleryIDs: projection.galleryIDs)
        .task(id: history.scope.storage.accountID) { await rules.load(history.scope.storage.accountID) }
        .background(NativeSearchPage(navigation: searchNavigation))
        .searchable(text: $query, isPresented: $searchNavigation.searchPresented, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "标题、作者或标签")
        .searchFocused($searchFocused)
        .onSubmit(of: .search) { searchFocused = false }
        .onChange(of: searchNavigation.searchPresented) { _, active in
            if !active { searchFocused = false }
        }
        .task(id: Search(text: term, revision: history.searchRevision)) {
            await history.search(term, delay: .milliseconds(140))
        }
        .navigationTitle("阅读历史").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { confirmClear = true }
                    .disabled(history.items.isEmpty || history.changing || history.loading)
            }
        }
        .alert("删除这本书的阅读历史？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { id in
            Button("删除历史", role: .destructive) {
                guard history.items.contains(where: { $0.id == id }) else { return }
                Task { await history.remove(id) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("将移除当前账号在 EH 和 EX 的这本书的阅读历史和续读进度。阅读分析将保留。")
        }
        .alert("清空当前账号的全部阅读历史？", isPresented: $confirmClear) {
            Button("清空阅读历史", role: .destructive) { Task { await history.clear() } }
            Button("取消", role: .cancel) {}
        } message: { Text("将清空此账号在 EH 和 EX 的阅读历史与续读进度。阅读分析将保留。") }
        .task(id: observeHistory) {
            guard !Task.isCancelled else { return }
            guard observeHistory else { history.stopMetadata(); return }
            await history.observeProgress()
        }
        .onChange(of: titleNetwork, initial: true) { _, status in
            switch status {
            case .checking: break
            case .online: history.setMetadataNetworkAvailability(true)
            case .offline: history.setMetadataNetworkAvailability(false)
            }
        }
        .refreshable { await history.load() }
        .onDisappear { history.stopMetadata() }
        .nativeTabPage(nonScrolling: empty)
    }
    private func progressDescription(_ entry: HistoryEntry) -> String {
        "第 \(entry.progress.index.displayNumber) / \(entry.summary.pageCount?.value ?? 0) 页 · \(modeName(entry.progress.readingMode))"
    }

    private func modeName(_ mode: ReadingMode) -> String {
        switch mode { case .leftToRight: "从左向右"; case .rightToLeft: "从右向左"; case .vertical: "连续纵向" }
    }
}

private struct VisibleHistoryMetadata: ViewModifier {
    let history: HistoryViewModel
    let entry: HistoryEntry
    private var galleryID: GalleryID { entry.id }
    @Environment(\.galleryCoverSlot) private var slot

    func body(content: Content) -> some View {
        let pass = slot?.admitsMetadata == true ? history.metadataPass : nil
        let measured = entry.summary.coverSize == nil ? slot?.measured : nil
        content
            .task(id: measured) {
                if let measured, measured.url == entry.summary.coverURL {
                    await history.rememberCoverSize(measured.size, for: entry)
                }
            }
            .onChange(of: pass, initial: true) { _, current in
                if current != nil { history.requestMetadata(galleryID) }
                else { history.cancelQueuedMetadata(galleryID) }
            }
            .onDisappear { history.cancelQueuedMetadata(galleryID) }
    }
}

struct OnlineResumeView: View {
    let services: AppContainer
    let pipeline: ImagePipeline
    let previews: PreviewImageLoader
    let reference: GalleryReference
    let scope: SessionScope
    let webtoonHint: Bool?
    let policy: OnlineResumePolicy
    @State private var start: (index: PageIndex, progress: ReadingProgress?)?
    @State private var failed = false
    @State private var retry = 0
    var body: some View {
        Group {
            if let start {
                OnlineReaderView(services: services, pipeline: pipeline, previews: previews, reference: reference,
                    index: start.index, scope: scope, resume: start.progress, webtoonHint: webtoonHint)
            } else {
                ReaderPresentationStatus {
                    if failed {
                        NativeStateView(title: "无法恢复阅读进度", message: "记录可能已删除或会话已变化，请关闭后重试。", symbol: "clock.arrow.circlepath", action: { retry += 1 })
                    } else {
                        ProgressView("正在恢复阅读进度…")
                    }
                }
            }
        }.task(id: retry) {
            guard start == nil else { return }
            failed = false
            do {
                let value = try await policy.load(galleryID: reference.key.galleryID, scope: scope,
                    history: services.history, sessions: services.sessions)
                try Task.checkCancellation()
                start = value
            } catch is CancellationError {} catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
