import Foundation
import Observation
import ErosCore
import ErosNetworking

@MainActor @Observable public final class CommentMutationModel {
    public enum Preparation { case loading, ready, retry, unresolved }
    public private(set) var preparation: Preparation = .loading
    public var text = ""
    public private(set) var draft: CommentDraft?
    public private(set) var busy = false
    public private(set) var refreshing = false
    public private(set) var checked = false
    public private(set) var resolving = false
    private var checkRevision = UUID()
    public private(set) var page: CommentPage?
    public private(set) var votes: [String:CommentVoteReceipt] = [:]
    public private(set) var message = ""
    public private(set) var conflict = false
    private let request: GalleryRequest
    private let service: CommentMutationService
    private let store: CommentDraftStore
    private let sessions: any SessionProvider
    private var cancellationRequested = false
    private var work: Task<CommentMutationResult, any Error>?
    private var readWork: Task<CommentPage, any Error>?
    private var saveWork: Task<Void,Never>?
    public init(request: GalleryRequest, service: CommentMutationService, store: CommentDraftStore, sessions: any SessionProvider, page: CommentPage?) {
        self.request=request;self.service=service;self.store=store;self.sessions=sessions;self.page=page
    }
    public var websiteURL: URL? {
        guard let url=(try? EndpointBuilder().detail(request))?.url else { return nil }
        var parts=URLComponents(url:url,resolvingAgainstBaseURL:false)
        if let action=draft?.action,case .vote(let id,_)=action { parts?.fragment="comment_"+id }
        return parts?.url
    }
    public var unresolved: Bool { draft?.state == .unknown || draft?.state == .submitting }
    public var canEdit: Bool { preparation == .ready && !busy }
    public var canOpenComposer: Bool { canEdit || (preparation == .unresolved && !busy) }
    public var canSend: Bool { canEdit && !conflict && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 65536 }
    public var canResolve: Bool { checked && !refreshing && !busy && draft?.state == .unknown }
    private func current() async -> Bool { (try? await sessions.current().scope)==request.scope }
    private func apply(_ value: CommentDraft, preservingEdits: Bool = false) {
        let edited = preservingEdits && text != (draft?.body ?? "")
        draft = value
        if !edited { text = value.body }
        preparation = unresolved ? .unresolved : .ready
        checked = false
        switch value.state {
        case .draft: message=value.reason == .cancelled ? "已结束等待，草稿保留。" : ""
        case .submitting,.unknown: message="结果待确认，请先刷新核对，避免重复提交。"
        case .confirmed: message=value.confirmedByUser ? "已由你确认操作结果。" : "操作已由网站确认。"
        case .rejected: message=value.reason == .unavailable ? "当前页面暂不支持此操作，草稿已保留。" : "操作被拒绝或权限不可用，草稿已保留。"
        }
    }
    public func load() async {
        guard !busy, !refreshing else { return }
        if canEdit, text != draft?.body { return }
        busy = true
        preparation = .loading
        checked = false
        defer { busy = false }
        do {
            let value = try await store.load(request: request)
            guard await current() else { throw AppError.staleSession }
            try Task.checkCancellation()
            apply(value, preservingEdits: true)
        } catch {
            preparation = .retry
            message = "草稿未能读取，请检查会话和本机存储。"
        }
    }
    private func reportSaveFailure(_ error: Error) {
        if error is DraftConflict {
            conflict = true
            OperationObservation.emit(.draftConflict)
            message = "另一页已更改草稿。请先复制当前输入，核对最新草稿后再编辑。"
            AppLog.shared.scheduleOperation(area:"comments", phase:"save", outcome:.failed(.init("COMMENT_DRAFT_CONFLICT")))
        } else if error as? CommentMutationError == .pending {
            message = "上次操作仍待核对，当前输入尚未保存。"
        } else {
            message = "草稿未能保存，请重试或复制正文留存。"
        }
    }

    public func reloadConflict() async {
        guard conflict, !busy, !unresolved else { return }
        saveWork?.cancel()
        busy = true
        defer { busy = false }
        do {
            let latest = try await store.load(request:request)
            guard await current(), !Task.isCancelled else { return }
            conflict = false
            apply(latest)
        } catch { message = "未能读取最新草稿，当前输入已保留。" }
    }

    public func scheduleSave() {
        saveWork?.cancel()
        guard canEdit, !conflict, text != draft?.body else { return }
        saveWork=Task { do { try await Task.sleep(for:.milliseconds(300)); _=await save() } catch {} }
    }
    public func save() async -> Bool { await save(text) }
    private func save(_ body: String) async -> Bool {
        guard canEdit, !conflict else { return false }
        do {
            let value = try await store.save(text: body, request: request, replacing: draft?.body ?? "")
            guard await current(), !Task.isCancelled, canEdit else { return false }
            draft = value
            return true
        } catch { if !Task.isCancelled { reportSaveFailure(error) };return false }
    }
    public func discard() async -> Bool {
        guard canEdit else { return false }
        saveWork?.cancel()
        guard await save("") else { return false }
        text = ""
        return true
    }
    public func prepareReply(commentID: String) async -> Bool {
        guard canEdit,
              let comment=page?.items.first(where:{$0.id==commentID}),let prefix=comment.replyPrefix else { return false }
        saveWork?.cancel();saveWork=nil;busy=true
        defer { busy=false }
        let proposed=text.hasPrefix(prefix) ? text : prefix+text
        guard proposed.utf8.count<=65536 else { message="草稿过长，请先缩短正文再回复。";return false }
        do {
            let saved=try await store.save(text:proposed,request:request, replacing:draft?.body ?? "")
            guard await current() else { return false }
            apply(saved);return true
        } catch { if await current() { reportSaveFailure(error) };return false }
    }
    public func post() async { if canSend { await perform(.post) } }
    public func vote(id: String, direction: CommentVoteDirection) async { await perform(.vote(id:id,direction:direction)) }
    private func perform(_ action: CommentAction) async {
        guard canEdit else { return }
        saveWork?.cancel();saveWork=nil;cancellationRequested=false;busy=true;message="";checked=false
        defer { busy=false;work=nil }
        do {
            let snapshot=text
            // A vote never writes the page's snapshot. Preserve any uncommitted edit in memory.
            let voting = action != .post
            if !voting {
                let saved = try await store.save(text:snapshot, request:request, replacing:draft?.body ?? "")
                guard await current() else { return }
                draft = saved
            }
            if cancellationRequested { message="已结束等待，草稿保留。";return }
            let mutation=try CommentMutation(request:request,action:action,text:voting ? "" : snapshot)
            let task=Task { try await service.perform(mutation, expectedBody: voting ? nil : snapshot) };work=task
            let result=try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            // A cancelled wait still publishes its persisted unknown outcome, but
            // an old owner/session can never publish into a current page.
            guard await current() else { return }
            let edited = voting && text != draft?.body
            let previous = draft
            apply(result.draft, preservingEdits: edited)
            if edited {
                text = snapshot
                if previous?.body != result.draft.body {
                    reportSaveFailure(DraftConflict.changed)
                }
            }
            if let page=result.page { self.page=page }
            if result.draft.state == .confirmed, let receipt=result.vote { votes[receipt.id]=receipt }
        } catch {
            guard await current() else { return }
            if error is DraftConflict || error as? CommentMutationError == .pending {
                reportSaveFailure(error)
                return
            }
            if let value = try? await store.load(request: request), await current() {
                apply(value, preservingEdits: true)
                if !unresolved, text != value.body {
                    message = "草稿未能保存，操作未提交。请重试或复制正文留存。"
                } else if message.isEmpty {
                    message = "操作未完成，请先检查草稿与上次结果。"
                }
            } else {
                preparation = .retry
                message = "操作记录未能读取，请重试读取草稿。"
            }
        }
    }
    public func acceptPage(_ page: CommentPage) {
        endConfirmation()
        self.page = page
        votes = [:]
    }

    public func refreshForConfirmation() async {
        guard !busy, !refreshing, preparation == .unresolved, let expected = draft?.operationID else { return }
        checked = false
        refreshing = true
        let revision = UUID()
        checkRevision = revision
        let task = Task { try await service.read(request: request) }
        readWork = task
        defer { refreshing = false; readWork = nil }
        do {
            let page = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard await current(), !Task.isCancelled, checkRevision == revision else { return }
            let value = try await store.load(request: request)
            guard await current(), !Task.isCancelled, checkRevision == revision else { return }
            apply(value)
            self.page = page
            votes = [:]
            guard value.operationID == expected else {
                message = "操作记录已变化，请重新刷新核对。"
                return
            }
            if value.state == .unknown {
                checked = true
                message = "请核对本次返回的评论，再确认操作结果。"
            }
        } catch {
            guard await current(), !Task.isCancelled, checkRevision == revision else { return }
            message = "刷新核对失败，请检查网络和本机存储后重试。"
        }
    }

    public func resolve(success: Bool) async -> Bool {
        guard canResolve, let operationID = draft?.operationID else { return false }
        busy = true
        resolving = true
        checked = false
        defer { busy = false; resolving = false }
        do {
            let value = try await store.resolve(request: request, operationID: operationID, success: success)
            guard await current() else { return false }
            apply(value,preservingEdits:true)
            if conflict { message = "操作已核对，当前输入与最新草稿仍有冲突。" }
            return true
        } catch {
            if await current() { message = "核对结果未能保存，请重新刷新。" }
            return false
        }
    }

    public func endConfirmation() {
        checkRevision = UUID()
        checked = false
        readWork?.cancel()
    }
    public func cancelWaiting() {
        endConfirmation()
        cancellationRequested = true
        work?.cancel()
        saveWork?.cancel()
    }
}
