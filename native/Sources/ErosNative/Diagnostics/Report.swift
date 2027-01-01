import Foundation

enum TracePage: String, Codable, Sendable {
    case app, library, search, folders, downloads, favorites, detail, comments, history, reader, settings, sheet, network, storage, other
    static func tab(_ value: Int) -> Self {
        switch value {
        case 0: .library
        case 1: .search
        case 2: .folders
        case 3: .settings
        default: .other
        }
    }
}
enum TraceAction: String, Codable, Sendable {
    case active, inactive, background, open, close, returnCommitted, returnCancelled, searchStillActive, focus, blur
    case loading, accepted, discarded, same, restored, changed, hidden, retry, started, succeeded, failed, unknown
    case cancelled, recovered, requestGet, requestWrite, cacheFailure, repeatedRead, duplicateCommand, missingStart
    case draftConflict, refreshFailure, tabChanged, submitted, noChange, other
}
enum TraceOperation: String, Codable, Sendable {
    case navigation = "return"
    case load, submit, read, write, request, cache, download, favorite, comment, search, reader, history, other
}
enum TraceFault: String, Codable, Sendable {
    case searchResidue, foregroundFlash, duplicateRead, commandMismatch, cacheRefetch, refreshFailed
    case writeUnknown, draftConflict, repeatedFailure, crash, hang, launch, memory, cpu, disk, uiUnexpected, noResponse, other
}
enum TraceGap: String, Codable, Sendable {
    case truncated, interrupted, clockChanged, missingFrames, unavailable, noContext, previousRun, paused, limited
}
enum TraceBin: String, Codable, Sendable {
    case fast, short, long, slow
    init(_ seconds: Double) {
        self = seconds < 0.1 ? .fast : seconds < 0.5 ? .short : seconds < 2 ? .long : .slow
    }
}
struct TracePoint: Codable, Sendable {
    let time: Date
    let page: TracePage
    let action: TraceAction
    var operation: TraceOperation?
    var bin: TraceBin?
}
struct ReportEvent: Codable, Sendable {
    let seq, ms: Int
    let page: TracePage
    let action: TraceAction
    let operation: TraceOperation?
    let bin: TraceBin?
}
struct ReportFrame: Codable, Sendable, Hashable {
    let uuid: String
    let offset: UInt32
    let thread: Int
    let attributed: Bool
    var parent: Int?
}
struct TraceBuild: Codable, Sendable, Equatable {
    let version: String
    let build: Int
    var valid: Bool {
        (1...99_999_999).contains(build) && version.range(of:#"^[1-9][0-9]{0,2}\.[0-9]{2}$"#,options:.regularExpression) != nil
    }
}
struct DiagnosticEnvelope: Codable, Sendable {
    enum Kind: String, Codable, Sendable { case manual, summary, incident, system }
    var schema = 1
    var reportID = UUID().uuidString.lowercased()
    var version: String
    var build: Int
    var startUTC, endUTC: String
    var kind: Kind
    var fault: TraceFault?
    var events: [ReportEvent]?
    var gaps: [TraceGap]?
    var counts: [String:Int]?
    var source: String?
    var triggerMs: Int?
    var frames: [ReportFrame]?
    var contextStart, contextEnd: String?
    var termination: String?
    var bin: TraceBin?

    init(_ kind: Kind, _ build: TraceBuild, _ start: Date, _ end: Date) {
        self.kind = kind
        version = build.version
        self.build = build.build
        startUTC = Self.utc(start)
        endUTC = Self.utc(end)
    }
    static func utc(_ date: Date) -> String {
        // Render the exact same millisecond used to compute relative event offsets.
        let value = millis(date)
        let seconds = Date(timeIntervalSince1970: Double(value / 1000))
        return seconds.ISO8601Format().dropLast() + String(format: ".%03dZ", value % 1000)
    }
    static func millis(_ date: Date) -> Int { Int((date.timeIntervalSince1970 * 1000).rounded(.down)) }
    func bytes() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }
}

struct TraceWindow: Sendable {
    let epoch: UUID
    let build: TraceBuild
    let start, end: Date
    let points: [TracePoint]
    let gaps: [TraceGap]
    static func trim(_ points: inout [TracePoint], gaps: inout Set<TraceGap>, at time: Date) {
        points.removeAll { time.timeIntervalSince($0.time) > 600 }
        if points.count > 1024 {
            points.removeFirst(points.count - 1024)
            gaps.insert(.truncated)
        }
    }

    func proposal(from: Date, to: Date, reason: TraceFault) -> DiagnosticEnvelope? {
        guard [.uiUnexpected,.noResponse,.other].contains(reason), from >= start, to <= end, from <= to else { return nil }
        var report = DiagnosticEnvelope(.manual,build,from,to)
        report.fault = reason
        report.events = events(from:from,to:to)
        report.gaps = gaps
        guard report.events?.isEmpty == false else { return nil }
        return report
    }
    func events(from: Date, to: Date) -> [ReportEvent] {
        points.filter { from <= $0.time && $0.time <= to }.enumerated().map { index, item in
            ReportEvent(seq:index+1,ms:DiagnosticEnvelope.millis(item.time)-DiagnosticEnvelope.millis(from),
                        page:item.page,action:item.action,operation:item.operation,bin:item.bin)
        }
    }
}

/// Keep comparisons at the owning view. The collector only sees the state transition.
struct VisibleRecheck<Value: Equatable> {
    private var known: Value?
    mutating func change(from old: Value?, to new: Value?, visible: Bool) -> TraceAction? {
        guard visible else { known = nil; return nil }
        if let old, new == nil { known = old; return .hidden }
        guard let new else { return nil }
        defer { known = nil }
        if let known { return new == known ? .restored : .changed }
        return old == nil ? .accepted : .changed
    }
}

struct DiagnosticStatus: Sendable {
    var collect = false
    var previewEpoch: UUID?
}

/// Local exports keep only the current session in memory. No reports or events are persisted.
actor DiagnosticStore {
    private let build: TraceBuild
    private let update: @Sendable (DiagnosticStatus) -> Void
    private let enabledKey = "ehako.localDiagnostics"
    private var collect = false
    private var visible = false
    private var epoch = UUID()
    private var points = [TracePoint]()
    private var gaps = Set<TraceGap>()

    init(build: TraceBuild, update: @escaping @Sendable (DiagnosticStatus) -> Void) {
        self.build = build
        self.update = update
    }

    func start() {
        collect = UserDefaults.standard.bool(forKey: enabledKey)
        publish()
    }

    private func publish() {
        update(DiagnosticStatus(collect: collect, previewEpoch: collect && visible ? epoch : nil))
    }

    func change(collect: Bool? = nil, clear: Bool = false) {
        if let collect {
            self.collect = collect
            UserDefaults.standard.set(collect, forKey: enabledKey)
        }
        if clear || !self.collect { scopeChanged() } else { publish() }
    }

    func scopeChanged() {
        epoch = UUID()
        points.removeAll()
        gaps.removeAll()
        publish()
    }

    func lifecycle(_ action: TraceAction, locked: Bool, allowed: Bool) {
        let wasVisible = visible
        visible = action == .active && !locked
        if locked { epoch = UUID() }
        if visible && !wasVisible { record(TracePoint(time: Date(), page: .app, action: .active)) }
        if wasVisible && !visible && collect { gaps.insert(.paused) }
        publish()
    }

    func record(_ point: TracePoint, dropped: Int = 0) {
        guard collect && visible else { return }
        if dropped > 0 { gaps.insert(.limited) }
        points.append(point)
        TraceWindow.trim(&points, gaps: &gaps, at: point.time)
    }

    func window() -> TraceWindow? {
        let now = Date()
        TraceWindow.trim(&points, gaps: &gaps, at: now)
        guard collect && visible, let start = points.first?.time, start <= now else { return nil }
        return TraceWindow(epoch: epoch, build: build, start: start, end: now, points: points, gaps: Array(gaps))
    }
}
