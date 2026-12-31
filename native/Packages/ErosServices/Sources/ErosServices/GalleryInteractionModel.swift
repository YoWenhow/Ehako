import Foundation
import Observation
import ErosCore
import ErosNetworking

@MainActor @Observable public final class GalleryInteractionModel {
    public private(set) var snapshot: GalleryInteractionSnapshot?
    public private(set) var record: GalleryInteractionRecord?
    public private(set) var readback: GalleryInteractionReadback?
    public private(set) var ratingUpdate: GalleryRatingUpdate?
    public private(set) var metadataSaveFailed=false
    public private(set) var busy=false
    public private(set) var loaded=false
    public private(set) var checked=false
    public private(set) var message=""
    public private(set) var verificationValue: String?
    public private(set) var readbackIsRating = false
    private let request: GalleryRequest
    private let service: GalleryInteractionService
    private let sessions: any SessionProvider
    private var ratingPreparation: GalleryRatingPreparation?
    private let startsWithRating: Bool
    private var work: Task<GalleryInteractionResult,any Error>?
    private var readWork:Task<GalleryInteractionReadback,any Error>?
    public init(request: GalleryRequest, service: GalleryInteractionService, sessions: any SessionProvider,
                snapshot: GalleryInteractionSnapshot?, ratingPreparation: GalleryRatingPreparation? = nil,
                startsWithRating: Bool = false) {
        self.request = request
        self.service = service
        self.sessions = sessions
        self.snapshot = snapshot
        self.ratingPreparation = ratingPreparation
        self.startsWithRating = startsWithRating
    }
    public var websiteURL:URL? { (try? EndpointBuilder().detail(request))?.url }
    public var unresolved:Bool { record?.state == .unknown || record?.state == .submitting }
    public var canSubmit:Bool { loaded && !busy && !unresolved }
    private func current() async -> Bool { (try? await sessions.current().scope)==request.scope }
    public var resolvesRating: Bool {
        if case .rating? = record?.action { return true }
        return false
    }

    private func accept(_ record: GalleryInteractionRecord?) {
        self.record = record
        switch record?.state {
        case .submitting, .unknown:
            message = resolvesRating ? "评分结果待确认。请读取当前评分后确认本次操作。" : "结果待确认。请先刷新或在网站核对，避免重复操作。"
        case .confirmed:
            if record?.confirmedByUser == true { message = "已由你确认操作结果。" }
            else { message = resolvesRating ? "网站已确认评分。" : "网站已确认，数据已读回。" }
        case .rejected: message="网站拒绝操作或当前权限不可用。"
        case .draft: message="操作未提交或已确认未成功。"
        case nil: message=""
        }
    }
    public func load() async {
        do {
            let value = try await service.store.load(request: request)
            guard await current(), !Task.isCancelled else { return }
            accept(value)
            loaded = true
            if startsWithRating, snapshot == nil, !unresolved { await loadRating() }
        } catch {
            if await current(), !Task.isCancelled { message = "操作记录读取失败，请检查会话或本机存储。" }
        }
    }

    public func loadRating() async {
        guard loaded, !busy, !unresolved else { return }
        busy = true
        defer { busy = false; readWork = nil }
        let task = Task { try await service.prepareRating(request: request) }
        readWork = task
        do {
            let value = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard await current(), !Task.isCancelled, !task.isCancelled else { return }
            snapshot = value.snapshot
            ratingPreparation = value.detail.ratingPreparation
            readbackIsRating = true
            readback = value
            accept(record)
        } catch {
            if await current(), !Task.isCancelled, !task.isCancelled { message = "无法读取当前站点的评分，请重试。" }
        }
    }

    private func apply(_ value: GalleryInteractionReadback) {
        snapshot = value.snapshot
        if value.detail.ratingPreparation != nil { ratingPreparation = value.detail.ratingPreparation }
        metadataSaveFailed = value.metadataSaveFailed
        readback = value
    }
    public func perform(_ action: GalleryInteractionAction, intent: GalleryTagIntent? = nil) async {
        guard canSubmit else { return };busy=true;checked=false;defer { busy=false;work=nil }
        let preparation = ratingPreparation
        verificationValue = nil
        var intended = intent
        if case .tag(let value) = action, let snapshot, intended == nil {
            intended = GalleryTagIntent.intent(for:value, in:snapshot)
            guard intended != nil else { message = "请刷新标签状态后再操作。"; return }
        }
        let task = Task { try await service.perform(action, request: request, ratingPreparation: preparation, intent:intended) }
        work = task
        do {
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard await current(), !Task.isCancelled else { return }
            accept(result.record)
            if let value = result.readback { readbackIsRating = false; apply(value) }
            if let update = result.rating {
                snapshot = (snapshot ?? update.baseline).applyingRating(update.receipt)
                ratingPreparation = update.preparation
                ratingUpdate = update
                if unresolved { message = "评分已更新，操作记录暂未保存。" }
            } else if case .rating = action {
                // A rejected submission may have used authority the server no longer accepts.
                ratingPreparation = nil
            }
        } catch {
            guard await current(), !Task.isCancelled else { return }
            message = "操作未开始，请检查上次结果。"
            if let value = try? await service.store.load(request: request), await current(), !Task.isCancelled { accept(value) }
        }
    }
    public func refresh() async {
        guard !busy else { return };busy=true;checked=false;defer { busy=false;readWork=nil }
        let expected=record?.id
        let verifying = unresolved
        let readsRating = verifying ? resolvesRating : startsWithRating
        verificationValue = nil
        let task = Task {
            if verifying { return try await service.verification(request:request) }
            if readsRating { return try await service.prepareRating(request: request, reuseRecent: false) }
            return try await service.read(request: request)
        }
        readWork = task
        do {
            let value=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard await current(), !Task.isCancelled, !task.isCancelled else { return }
            let stored=try await service.store.load(request:request);guard await current(), !Task.isCancelled else { return }
            guard !task.isCancelled else { return }
            accept(stored)
            guard stored?.id == expected else { message = "操作记录已变化，请重新核对。"; return }
            readbackIsRating = readsRating
            apply(value)
            guard verifying, let stored, stored.state == .unknown else { return }
            switch stored.action {
            case .rating:
                if let own = value.snapshot.personalRating {
                    verificationValue = String(format:"当前个人评分 %.1f 星", own)
                } else if value.snapshot.hasPersonalRating == false { verificationValue = "当前尚未评分" }
                else { verificationValue = "未能读取个人评分，请在网站核对。" }
            case .tag(let tag):
                let vote = value.snapshot.tags.first { $0.id == tag.canonical }?.vote
                switch vote {
                case 1: verificationValue = "当前个人票为赞成（+1）"
                case -1: verificationValue = "当前个人票为反对（−1）"
                case 0: verificationValue = "当前未投票（0）"
                default: verificationValue = "未能读取个人票，请在网站核对。"
                }
            }
            // The explicit decision remains the user's, including when only the website can confirm.
            checked = true
        } catch { if await current() { message="刷新失败，请检查网络后重试。" } }
    }
    public func resolve(success: Bool) async {
        guard checked,!busy,record?.state == .unknown,let id=record?.id else { return }
        do { let value=try await service.store.resolve(id:id,success:success,request:request);guard await current() else { return };accept(value);checked=false }
        catch { checked=false;message="记录已变化，请重新刷新核对。" }
    }
    public func cancel() { checked = false; work?.cancel();readWork?.cancel() }
}
