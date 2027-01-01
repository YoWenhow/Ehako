import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

struct DiagnosticPanel {
    var confirmOff = false
    var confirmClear = false
    var snapshot: TraceWindow?
    var empty = false
}

struct DiagnosticSection: View {
    @Binding var panel: DiagnosticPanel
    @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
    private var status: DiagnosticStatus { diagnostics.status }
    private var vault: DiagnosticStore { diagnostics.vault }
    var body: some View {
        Section {
            Toggle("采集运行诊断",isOn: Binding(get:{ status.collect },set:{ on in
                if on { Task { await vault.change(collect:true) } } else { panel.confirmOff = true }
            }))
            Button("导出诊断报告", systemImage: "square.and.arrow.up", action: preview)
                .disabled(status.previewEpoch == nil)
            Button("清理本机诊断",role:.destructive) { panel.confirmClear = true }
        } header: { Text("运行诊断") }
    }

    private func preview() {
        Task {
            if let window = await vault.window(), window.epoch == status.previewEpoch { panel.snapshot = window }
            else { panel.empty = true }
        }
    }
}

/// The Form owns a single presenter, independent of row reuse and pending-report changes.
struct DiagnosticPresentation: ViewModifier {
    @Binding var panel: DiagnosticPanel
    @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
    private var vault: DiagnosticStore { diagnostics.vault }

    func body(content: Content) -> some View {
        content
        .alert("关闭采集并清理本机诊断？",isPresented:$panel.confirmOff) {
            Button("关闭并清理",role:.destructive) { Task { await vault.change(collect:false) } }
            Button("取消",role:.cancel) {}
        } message: {
            Text("停止采集并删除本机现场。已导出的文件不受影响。")
        }
        .alert("清理本机诊断？",isPresented:$panel.confirmClear) {
            Button("清理",role:.destructive) { Task { await vault.change(clear:true) } }
            Button("取消",role:.cancel) {}
        } message: {
            Text("删除本机现场。采集开关、应用日志和已导出的文件不受影响。")
        }
        .alert("暂无可用的诊断现场",isPresented:$panel.empty) { Button("好") {} }
        .onChange(of:diagnostics.status.previewEpoch) { _,token in if token != panel.snapshot?.epoch { panel.snapshot = nil } }
        .sheet(item:$panel.snapshot) { window in
            ReportPreview(window:window) { panel.snapshot = nil }
        }
    }
}

private struct LocalReportExport: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
            .suggestedFileName("Ehako-Diagnostics.json")
    }
}

extension TraceWindow: Identifiable { var id: UUID { epoch } }

private struct ReportPreview: View {
    let window: TraceWindow
    @ObservedObject private var diagnostics = RuntimeDiagnostics.shared
    let close: () -> Void
    @State private var reason = TraceFault.uiUnexpected
    @State private var lower: Double
    @State private var upper: Double
    @State private var preview: Preview?
    @State private var sending = false
    @State private var failed = false
    private struct Selection: Equatable, Sendable {
        let from,to: Date
        let reason: TraceFault
    }
    private struct Preview: Sendable {
        let selection: Selection
        let report: DiagnosticEnvelope
        let data: Data
    }
    init(window: TraceWindow, close: @escaping () -> Void) {
        self.window = window
        self.close = close
        let span = window.end.timeIntervalSince(window.start)
        _lower = State(initialValue: max(0, span - 120))
        _upper = State(initialValue: span)
    }

    private var span: Double { window.end.timeIntervalSince(window.start) }
    private var selection: Selection {
        Selection(from:lower >= span ? window.end : max(window.start,window.start.addingTimeInterval(lower)),
                  to:upper >= span ? window.end : window.start.addingTimeInterval(upper),reason:reason)
    }
    private func stamp(_ date: Date) -> String { date.formatted(date:.omitted,time:.standard) }
    private func recent(_ seconds: Double) { lower = max(0,span-seconds); upper = span }
    var body: some View {
        NavigationStack {
            Form {
                if window.epoch == diagnostics.status.previewEpoch {
                    Section("可用现场 \(stamp(window.start)) 至 \(stamp(window.end))") {
                        Picker("问题",selection:$reason) {
                            Text("界面异常").tag(TraceFault.uiUnexpected)
                            Text("操作无效").tag(TraceFault.noResponse)
                            Text("其他").tag(TraceFault.other)
                        }
                        HStack {
                            Button("近 30 秒") { recent(30) }
                            Spacer()
                            Button("近 2 分钟") { recent(120) }
                            Spacer()
                            Button("近 5 分钟") { recent(300) }
                        }.buttonStyle(.borderless)
                        if span > 0 {
                            Text("开始 \(stamp(selection.from))")
                            Slider(value:Binding(get:{ lower },set:{ lower = min(upper,$0) }),in:0...span)
                                .accessibilityLabel("开始时刻").accessibilityValue(stamp(selection.from))
                            Text("结束 \(stamp(selection.to))")
                            Slider(value:Binding(get:{ upper },set:{ upper = max(lower,$0) }),in:0...span)
                                .accessibilityLabel("结束时刻").accessibilityValue(stamp(selection.to))
                        }
                    }
                    Section("报告预览") {
                        if let preview, preview.selection == selection {
                            Text("\(preview.report.events?.count ?? 0) 条事件，共 \(preview.data.count) 字节")
                            if !window.gaps.isEmpty { Text("现场有间断或截断，详见预览中的 gaps。").foregroundStyle(.secondary) }
                            DisclosureGroup("查看完整报告") {
                                Text(verbatim:String(decoding:preview.data,as:UTF8.self))
                                    .font(.caption.monospaced()).textSelection(.enabled)
                            }
                        } else { Text("此时间段没有可用事件，请调整范围。") }
                    }
                    Text("仅导出预览中的 JSON。请在系统分享菜单中选择存储位置或接收人。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .disabled(sending)
            .navigationTitle("导出诊断报告")
            .navigationBarTitleDisplayMode(.inline)
            .task(id:selection) {
                let range = selection
                guard preview?.selection != range else { return }
                let value = await Task.detached(priority:.userInitiated) { [window] () -> Preview? in
                    guard let report = window.proposal(from:range.from,to:range.to,reason:range.reason),
                          let data = try? report.bytes() else { return nil }
                    return Preview(selection:range,report:report,data:data)
                }.value
                if !Task.isCancelled, range == selection { preview = value }
            }
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("取消") { close() }.disabled(sending) }
                ToolbarItem(placement:.confirmationAction) {
                    if let preview, preview.selection == selection, window.epoch == diagnostics.status.previewEpoch {
                        ShareLink(item: LocalReportExport(data: preview.data), preview: SharePreview("Ehako-Diagnostics.json")) {
                            Text("导出")
                        }
                    }
                }
            }
            .interactiveDismissDisabled(sending)
        }
    }
}
