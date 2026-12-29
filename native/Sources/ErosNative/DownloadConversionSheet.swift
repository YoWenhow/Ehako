import SwiftUI
import ErosCore
import ErosPersistence
import ErosServices

struct DownloadConversionRequest: Identifiable {
    let id = UUID()
    let title: String
    let target: DownloadLibraryTarget?
    let item: UUID?

    init(title: String, target: DownloadLibraryTarget? = nil, item: UUID? = nil) {
        self.title = title
        self.target = target
        self.item = item
    }
}

struct DownloadConversionSheet: View {
    let request: DownloadConversionRequest
    let database: SQLiteDatabase
    let coordinator: DownloadCoordinator
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var batch: DownloadConversionBatch
    @State private var worker: Task<Void, Never>?

    init(request: DownloadConversionRequest, scope: SessionScope, database: SQLiteDatabase, coordinator: DownloadCoordinator) {
        self.request = request
        self.database = database
        self.coordinator = coordinator
        _batch = State(initialValue: DownloadConversionBatch(scope: scope, target: request.target, item: request.item))
    }

    var body: some View {
        @Bindable var batch = batch
        NavigationStack {
            List {
                Section {
                    LabeledContent("范围", value: request.title)
                    Picker("转换方向", selection: $batch.packing) {
                        Text("独立图片转 CBZ").tag(true)
                        Text("CBZ 转独立图片").tag(false)
                    }.disabled(batch.loading || batch.pending != nil || !batch.progress.isEmpty || worker != nil)
                    if batch.loading { ProgressView("核对下载记录…") }
                    else { summary }
                    if let message = batch.message { Text(message).foregroundStyle(.secondary) }
                } footer: {
                    Text("逐本在本机转换，校验并读回成功后才清理原文件。取消后可从同一范围继续。")
                }
                Section {
                    ForEach(batch.rows) { row in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(row.item.summary.title).lineLimit(2)
                            Text(detail(row)).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("转换存储格式")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() }.disabled(worker != nil) } }
            .interactiveDismissDisabled(worker != nil)
            .task(id: request.id) { await batch.load(database: database, coordinator: coordinator) }
            .onChange(of: scenePhase) { if scenePhase == .background { worker?.cancel() } }
            .onDisappear { worker?.cancel() }
        }
    }

    @ViewBuilder private var summary: some View {
        let eligible = batch.eligible
        let estimate = eligible.compactMap { $0.preview?.requiredSpace }.max() ?? 0
        if estimate > 0 {
            LabeledContent("单本预计最多需预留", value: ByteCountFormatter.string(fromByteCount: estimate, countStyle: .file))
        }
        if batch.removed > 0 { Text("已删除或离开当前范围 \(batch.removed) 本，已跳过。") }
        if batch.progress.isEmpty && batch.pending == nil {
            Text("可转换 \(eligible.count) · 跳过 \(batch.rows.count - eligible.count)")
        } else {
            let remaining = batch.pending?.count ?? 0
            let processed = batch.completed + batch.failed
            ProgressView(value: Double(processed), total: Double(max(1, processed + remaining)))
            Text("成功 \(batch.completed) · 失败 \(batch.failed) · 剩余 \(remaining)")
        }
        if let worker {
            Button("取消转换", role: .cancel) { worker.cancel() }
        } else {
            if !eligible.isEmpty {
                let title = batch.pending != nil ? "继续上次转换" :
                    request.target == .all ? "开始转换当前账号全部符合条件的下载" : "开始转换"
                Button(title) {
                    worker = Task {
                        defer { worker = nil }
                        await batch.run(coordinator: coordinator)
                    }
                }
            }
            if batch.needsRecheck {
                Button("重新核对") {
                    worker = Task {
                        defer { worker = nil }
                        await batch.load(database: database, coordinator: coordinator)
                    }
                }
            }
        }
    }

    private func detail(_ row: DownloadConversionBatch.Row) -> String {
        if batch.current == row.id { return "正在转换和校验…" }
        if let message = batch.progress[row.id] ?? row.skip(batch.packing) { return message }
        if row.preview?.pending != nil { return "继续未完成的转换" }
        return row.preview?.packed == true ? "CBZ → 独立图片" : "独立图片 → CBZ"
    }
}
