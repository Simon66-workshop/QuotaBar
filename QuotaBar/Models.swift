import Foundation

enum LaneKey: String, CaseIterable, Identifiable {
    case grok, cursor, bot, gpt, google
    var id: String { rawValue }

    var title: String {
        switch self {
        case .grok: "Grok"
        case .cursor: "Cursor"
        case .bot: "Grok Bot"
        case .gpt: "ChatGPT"
        case .google: "Google / Antigravity"
        }
    }

    var letter: String {
        switch self {
        case .grok: "G"
        case .cursor: "C"
        case .bot: "B"
        case .gpt: "O"
        case .google: "GO"
        }
    }

    /// Cursor and Grok Bot bill against the same weekly pool as Grok.
    /// They are not separate bar, tooltip, or panel items.
    var foldedIntoGrok: Bool { self == .cursor || self == .bot }

    static let sharedPoolCaption = "Shared Grok + Cursor + Bot pool"

    var windowShort: String {
        switch self {
        case .grok: "week"
        case .cursor: "month"
        case .bot: "week"
        case .gpt: "cap"
        case .google: "—"
        }
    }
}

enum Tone: String, Equatable {
    case ok, warn, crit, empty, error
}

struct LaneDetail: Identifiable {
    var id: String { label }
    var label: String
    var usedPct: Double
}

struct Lane: Identifiable {
    var id: LaneKey { key }
    var key: LaneKey
    var usedPct: Double?
    var remainingPct: Double?
    var label: String
    var sub: String
    var tone: Tone
    var details: [LaneDetail]
    /// Window column. Defaults to the lane's short label (`5h`, `week`, …).
    var window: String
    /// Official Antigravity groups.
    var googleGroups: [GoogleQuotaGroup] = []
    var googleLastSuccessAt: Date?
    var googleRefreshFailure: String?

    var isGoogleStale: Bool { googleRefreshFailure != nil }

    var googleStaleNote: String? {
        guard let googleLastSuccessAt, let googleRefreshFailure else { return nil }
        let lastSuccess = googleLastSuccessAt.formatted(date: .abbreviated, time: .shortened)
        return "Stale · last successful update \(lastSuccess) · refresh failed: \(googleRefreshFailure)"
    }

    var googleMenuGroup: GoogleQuotaGroup? {
        googleGroups.first { $0.name == "Gemini Models" }
    }

    var googleDisplayGroups: [GoogleQuotaGroup] {
        guard let primary = googleMenuGroup else { return googleGroups }
        return [primary] + googleGroups.filter { $0.id != primary.id }
    }

    /// Shared by tooltip and Copy; every official group stays under Google.
    var googleSummaryLines: [String] {
        guard key == .google else { return [] }
        var lines = ["GO Google / Antigravity · \(sub)"]
        if let googleStaleNote { lines.append(googleStaleNote) }
        for group in googleDisplayGroups {
            lines.append("Antigravity · \(group.name)\(group.name == "Claude and GPT models" ? " (Antigravity only)" : "")")
            for period in GoogleQuotaPeriod.allCases {
                if let bucket = group.bucket(for: period) {
                    lines.append("  \(period.title) · \(bucket.summary)")
                } else {
                    lines.append("  \(period.title) · \(group.unavailableLabel(for: period))")
                }
            }
            for bucket in group.additionalBuckets {
                lines.append("  \(bucket.summary)")
            }
        }
        return lines
    }

    var showsOnBar: Bool { tone != .empty }

    static func empty(_ key: LaneKey, sub: String) -> Lane {
        Lane(key: key, usedPct: nil, remainingPct: nil, label: "—", sub: sub, tone: .empty, details: [], window: key.windowShort)
    }

    static func error(_ key: LaneKey, message: String) -> Lane {
        Lane(key: key, usedPct: nil, remainingPct: nil, label: "—", sub: message, tone: .error, details: [], window: key.windowShort)
    }

    static func used(_ key: LaneKey, percent: Double, sub: String, details: [LaneDetail] = [], window: String? = nil) -> Lane {
        let used = min(100, max(0, percent.rounded()))
        // 85 / 95 so a typical 60–80% day stays neutral on the bar.
        let tone: Tone = used >= 95 ? .crit : used >= 85 ? .warn : .ok
        return Lane(
            key: key,
            usedPct: used,
            remainingPct: 100 - used,
            label: "\(Int(used))%",
            sub: sub,
            tone: tone,
            details: details,
            window: window ?? key.windowShort
        )
    }
}

enum GoogleQuotaPeriod: String, CaseIterable {
    case current = "5h"
    case weekly

    var title: String { self == .current ? "Current usage (5h)" : "Weekly limit" }
    var barMark: String { self == .current ? "5h" : "W" }
}

struct GoogleQuotaGroup: Identifiable {
    var id: String { name }
    var name: String
    var description: String
    var buckets: [GoogleQuotaBucket]

    /// Only the official window field determines the period. Do not guess between duplicates.
    func bucket(for period: GoogleQuotaPeriod) -> GoogleQuotaBucket? {
        let matches = buckets.filter { $0.window == period.rawValue }
        return matches.count == 1 ? matches.first : nil
    }

    func unavailableLabel(for period: GoogleQuotaPeriod) -> String {
        buckets.contains { $0.window == period.rawValue } ? "Ambiguous window" : "Not provided"
    }

    var additionalBuckets: [GoogleQuotaBucket] {
        let periodIDs = Set(GoogleQuotaPeriod.allCases.compactMap { bucket(for: $0)?.id })
        return buckets.filter { !periodIDs.contains($0.id) }
    }
}

struct GoogleQuotaBucket: Identifiable {
    var id: String
    var name: String
    var window: String
    var remainingFraction: Double
    var resetTime: Date?

    var usedPct: Double { (1 - remainingFraction) * 100 }
    var shownUsedPct: Int { Int(usedPct.rounded()) }
    var shownRemainingPct: Int { 100 - shownUsedPct }
    var tone: Tone { shownUsedPct >= 95 ? .crit : shownUsedPct >= 85 ? .warn : .ok }
    var windowLabel: String { window == "weekly" ? "week" : window }

    var summary: String {
        "\(name) [\(id)] · \(shownUsedPct)% used / \(shownRemainingPct)% left · \(window) · \(resetLabel())"
    }

    func resetLabel(timeZone: TimeZone = .current) -> String {
        guard let resetTime else { return "reset time not provided" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "MMM d, h:mm a z"
        return "resets \(formatter.string(from: resetTime))"
    }
}

enum DiskKind: String {
    case internalDrive = "Internal"
    case external = "External"
    case image = "Image"
}

struct DiskHealth: Equatable {
    var smart: String
    var bus: String
    var temperature: String?
    var note: String

    var line: String {
        var parts = [smart]
        if !bus.isEmpty { parts.append(bus) }
        if let temperature { parts.append(temperature) }
        if !note.isEmpty { parts.append(note) }
        return parts.joined(separator: "  ·  ")
    }
}

struct DiskVolume: Identifiable, Equatable {
    var id: String
    var name: String
    var path: String
    var kind: DiskKind
    var totalBytes: Int64
    var freeBytes: Int64
    var usedPct: Double
    var readBps: Double? = nil
    var writeBps: Double? = nil
    var isReadOnly: Bool
    var isRoot: Bool
    var justChanged: String?
    var suggestedIgnore: Bool
    var ignoreHint: String?

    var usedBytes: Int64 { max(0, totalBytes - freeBytes) }

    var tone: Tone {
        // Disks often sit at 70–85%. Only shout when actually tight.
        if usedPct >= 96 { return .crit }
        if usedPct >= 90 || isReadOnly { return .warn }
        return .ok
    }

    var statusLabel: String {
        if isReadOnly { return "Read-only" }
        if usedPct >= 96 { return "Full" }
        if usedPct >= 90 { return "Almost full" }
        guard let readBps, let writeBps else { return "—" }
        if readBps + writeBps >= 20_000_000 { return "Busy" }
        if readBps + writeBps < 50_000 { return "Idle" }
        return "OK"
    }

    var sizeLabel: String {
        "\(Self.bytes(freeBytes)) free of \(Self.bytes(totalBytes))"
    }

    var rateLabel: String {
        guard readBps != nil || writeBps != nil else { return "—" }
        if let readBps, let writeBps, readBps + writeBps < 50_000 { return "idle" }
        return "↓ \(readBps.map(Self.rate) ?? "—")  ↑ \(writeBps.map(Self.rate) ?? "—")"
    }

    var kindLabel: String { kind.rawValue }

    var freeLabel: String { Self.bytes(freeBytes) }

    var totalLabel: String { Self.bytes(totalBytes) }

    /// Largest total capacity first. Ties use volume name, then volume ID, so numbers stay stable.
    static func externalOrder(_ a: Self, _ b: Self) -> Bool {
        if a.totalBytes != b.totalBytes { return a.totalBytes > b.totalBytes }
        if a.name != b.name { return a.name < b.name }
        return a.id < b.id
    }

    /// Pass all mounted disks, including hidden ones, to keep their numbers reserved.
    static func numberedExternals(in disks: [Self]) -> [(disk: Self, letter: String)] {
        disks.filter { $0.kind == .external }.sorted(by: externalOrder).enumerated().map {
            (disk: $0.element, letter: "E\($0.offset)")
        }
    }

    /// Use the full mounted set before selecting visible or hidden rows.
    static func assignedLetters(in disks: [Self]) -> [String: String] {
        var letters = Dictionary(uniqueKeysWithValues: numberedExternals(in: disks).map { ($0.disk.id, $0.letter) })
        for disk in disks where disk.kind != .external { letters[disk.id] = "D" }
        return letters
    }

    var rateShort: String {
        guard readBps != nil || writeBps != nil else { return "—" }
        if let readBps, let writeBps, readBps + writeBps < 50_000 { return "—" }
        return "↓\(readBps.map(Self.compact) ?? "—") ↑\(writeBps.map(Self.compact) ?? "—")"
    }

    static func bytes(_ n: Int64) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useMB, .useGB, .useTB]
        f.countStyle = .file
        f.includesUnit = true
        return f.string(fromByteCount: n)
    }

    static func rate(_ bps: Double) -> String {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useKB, .useMB, .useGB]
        f.countStyle = .binary
        f.includesUnit = true
        return f.string(fromByteCount: Int64(max(0, bps))) + "/s"
    }

    static func compact(_ bps: Double) -> String {
        let n = max(0, bps)
        if n < 1_024 { return "0" }
        if n < 1_048_576 { return "\(Int((n / 1_024).rounded()))K" }
        if n < 1_073_741_824 { return String(format: "%.1fM", n / 1_048_576) }
        return String(format: "%.1fG", n / 1_073_741_824)
    }
}

struct MemoryUsage: Equatable {
    var usedBytes: UInt64
    var totalBytes: UInt64

    var usedPct: Double {
        guard totalBytes > 0 else { return 0 }
        return min(100, max(0, Double(usedBytes) / Double(totalBytes) * 100))
    }

    var shownPct: Int { Int(usedPct.rounded()) }
    var barLabel: String { "M \(shownPct)%" }

    /// Match disk usage colors; this is occupancy, not macOS memory pressure.
    var tone: Tone {
        if usedPct >= 96 { return .crit }
        if usedPct >= 90 { return .warn }
        return .ok
    }

    /// Binary GB, so a Mac with 16 GiB of physical RAM reads 16.0 GB.
    var sizeLabel: String {
        let gb = 1_073_741_824.0
        return String(format: "%.1f / %.1f GB used", Double(usedBytes) / gb, Double(totalBytes) / gb)
    }
}

struct CpuTopology: Equatable {
    enum Kind: String {
        case superCore = "Super"
        case performance = "Performance"
        case efficiency = "Efficiency"
        case all = "Logical CPUs"

        var mark: String { String(rawValue.prefix(1)) }
    }

    struct Group: Equatable {
        let kind: Kind
        let coreCount: Int?
        let indices: [Int]

        var countLabel: String {
            guard let coreCount else { return "\(indices.count) logical CPUs" }
            if kind != .all { return "\(kind.mark) \(coreCount)" }
            let cores = "\(coreCount) \(coreCount == 1 ? "core" : "cores")"
            return coreCount == indices.count ? cores : "\(cores) · \(indices.count) logical"
        }
    }

    var groups: [Group] = []
    var countLabel: String { groups.map(\.countLabel).joined(separator: " · ") }
    var logicalCount: Int { groups.reduce(0) { $0 + $1.indices.count } }

    static func singleGroup(logical: Int, physical: Int?) -> CpuTopology {
        let physical = physical.flatMap { $0 > 0 && $0 <= logical ? $0 : nil }
        return CpuTopology(groups: [
            Group(kind: .all, coreCount: physical, indices: Array(0..<logical)),
        ])
    }

    /// Resolve slot types against the kernel's tier counts before labeling any readings.
    static func grouped(levels: [(kind: Kind, physical: Int, logical: Int)], markers: [String]) -> CpuTopology? {
        let kinds = levels.map(\.kind)
        guard kinds.count > 1, Set(kinds).count == kinds.count, !kinds.contains(.all),
              levels.reduce(0, { $0 + $1.logical }) == markers.count else { return nil }
        let hasSuper = kinds.contains(.superCore)
        var groups: [Group] = []
        for level in levels {
            let marker: String
            switch level.kind {
            case .superCore: marker = "P"
            case .performance: marker = hasSuper ? "M" : "P"
            case .efficiency: marker = "E"
            case .all: return nil
            }
            let indices = markers.indices.filter { markers[$0] == marker }
            guard level.physical > 0, level.physical <= level.logical,
                  indices.count == level.logical else { return nil }
            groups.append(Group(kind: level.kind, coreCount: level.physical, indices: indices))
        }
        return CpuTopology(groups: groups)
    }
}

struct CpuUsage: Equatable {
    var topology = CpuTopology()
    var totalPercent: Int?
    var corePercentages: [Int?] = []
    var tone: Tone = .empty

    var percentLabel: String? { totalPercent.map { "\($0)%" } }
    var barLabel: String { "CPU \(percentLabel ?? "—")" }

    var detailLabel: String {
        let usage = percentLabel ?? "Unavailable"
        let counts = topology.countLabel
        return counts.isEmpty ? usage : "\(usage) · \(counts)"
    }

    var summary: String { "CPU \(detailLabel)" }

    var averageLine: String? {
        guard totalPercent != nil else { return nil }
        let averages = topology.groups.map { group in
            let values = group.indices.compactMap { corePercent(at: $0) }
            let label = group.kind == .all ? "Logical CPU avg" : "\(group.kind.mark) avg"
            guard !values.isEmpty else { return "\(label) —" }
            let average = Double(values.reduce(0, +)) / Double(values.count)
            return "\(label) \(Int(average.rounded()))%"
        }
        return averages.isEmpty ? nil : averages.joined(separator: " · ")
    }

    func corePercent(at index: Int) -> Int? {
        corePercentages.indices.contains(index) ? corePercentages[index] : nil
    }

    /// Color requires two consecutive samples at the threshold. The number stays live.
    static func tone(current: Double, previous: Double?) -> Tone {
        let sustained = min(current, previous ?? 0)
        if sustained >= 96 { return .crit }
        if sustained >= 90 { return .warn }
        return .ok
    }
}

struct GpuUsage: Equatable, Sendable {
    var totalPercent: Double? = nil
    var rendererPercent: Double? = nil
    var tilerPercent: Double? = nil
    var usedBytes: UInt64? = nil
    var allocatedBytes: UInt64? = nil
    var tone: Tone = .empty

    var percentLabel: String? { Self.percentLabel(totalPercent) }
    var barLabel: String { "GPU \(percentLabel ?? "—")" }
    var summary: String { "GPU \(percentLabel ?? "Unavailable")" }
    var engineLabel: String {
        "Renderer \(Self.percentLabel(rendererPercent) ?? "—") · Tiler \(Self.percentLabel(tilerPercent) ?? "—")"
    }
    var memoryLabel: String { "\(Self.sizeLabel(usedBytes)) / \(Self.sizeLabel(allocatedBytes))" }

    private static func percentLabel(_ percent: Double?) -> String? {
        percent.map { String(format: "%.0f%%", $0.rounded()) }
    }

    private static func sizeLabel(_ bytes: UInt64?) -> String {
        bytes.map { String(format: "%.1f GB", Double($0) / 1_073_741_824) } ?? "—"
    }
}

enum MenuBarItem: String, CaseIterable, Identifiable {
    case quotas, forwarder, egress, disks, cpu, gpu, memory

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quotas: "各大模型额度（Codex / GO / Grok / Cursor）"
        case .forwarder: "转发器状态灯"
        case .egress: "出口 IP 健康灯"
        case .disks: "磁盘空间"
        case .cpu: "CPU 占用率"
        case .gpu: "GPU 占用率"
        case .memory: "内存占用"
        }
    }

    private var preferenceKey: String { "qb.bar.\(rawValue)" }

    static var all: Set<Self> { Set(allCases) }

    static func enabled(in defaults: UserDefaults) -> Set<Self> {
        Set(allCases.filter { defaults.object(forKey: $0.preferenceKey) as? Bool ?? true })
    }

    func setEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: preferenceKey)
    }
}

struct Snapshot {
    private var byKey: [LaneKey: Lane]
    var fetchedAt: Date

    subscript(_ key: LaneKey) -> Lane {
        byKey[key] ?? UsageSources.emptyLane(key)
    }

    mutating func update(_ lane: Lane) {
        byKey[lane.key] = lane
    }

    mutating func updateGoogle(_ result: Lane, at date: Date = Date()) {
        var lane = result
        if result.tone == .error {
            let previous = self[.google]
            if previous.googleLastSuccessAt != nil {
                lane = previous
                lane.googleRefreshFailure = result.sub
            }
        } else {
            lane.googleLastSuccessAt = date
            lane.googleRefreshFailure = nil
        }
        update(lane)
    }

    var lanes: [Lane] { LaneKey.allCases.map { self[$0] } }
    /// Menu bar lanes. Cursor and Grok Bot stay off; their pool is G.
    var barLanes: [Lane] { lanes.filter { $0.showsOnBar && !$0.key.foldedIntoGrok } }

    func isLinked(_ key: LaneKey) -> Bool {
        let tone = self[key].tone
        return tone != .empty && tone != .error
    }

    static func assemble(_ lanes: [Lane], fetchedAt: Date = Date()) -> Snapshot {
        var dict: [LaneKey: Lane] = [:]
        for lane in lanes { dict[lane.key] = lane }
        return Snapshot(byKey: dict, fetchedAt: fetchedAt)
    }

    static var vacant: Snapshot {
        assemble([], fetchedAt: .distantPast)
    }

    struct BarToken: Equatable {
        var text: String
        var tone: Tone
    }

    var menuTitle: String {
        Self.title(from: Self.barGroups(lanes: barLanes, disks: []))
    }

    func barGroups(
        disks: [DiskVolume], hiddenDisks: [DiskVolume] = [], memory: MemoryUsage? = nil,
        cpu: CpuUsage = CpuUsage(), gpu: GpuUsage = GpuUsage(),
        items: Set<MenuBarItem> = MenuBarItem.all, forwarder: [BarToken] = [], egress: [BarToken] = []
    ) -> [[BarToken]] {
        Self.barGroups(
            lanes: barLanes, disks: disks, hiddenDisks: hiddenDisks, memory: memory, cpu: cpu, gpu: gpu,
            items: items, forwarder: forwarder, egress: egress
        )
    }

    func barTitle(
        disks: [DiskVolume], hiddenDisks: [DiskVolume] = [], memory: MemoryUsage? = nil,
        cpu: CpuUsage = CpuUsage(), gpu: GpuUsage = GpuUsage()
    ) -> String {
        Self.title(from: barGroups(disks: disks, hiddenDisks: hiddenDisks, memory: memory, cpu: cpu, gpu: gpu))
    }

    /// One group per provider, disk, RAM, CPU, or GPU, joined later with ` · `.
    /// G represents the shared Grok, Cursor, and Grok Bot pool.
    /// GO has independently colored 5h and weekly figures.
    static func barGroups(
        lanes: [Lane], disks: [DiskVolume], hiddenDisks: [DiskVolume] = [],
        memory: MemoryUsage? = nil, cpu: CpuUsage = CpuUsage(), gpu: GpuUsage = GpuUsage(),
        items: Set<MenuBarItem> = MenuBarItem.all, forwarder: [BarToken] = [], egress: [BarToken] = []
    ) -> [[BarToken]] {
        var groups: [[BarToken]] = []
        for lane in lanes where items.contains(.quotas) && !lane.key.foldedIntoGrok {
            if lane.key == .google {
                let group = lane.googleMenuGroup
                groups.append(GoogleQuotaPeriod.allCases.map { period in
                    let bucket = group?.bucket(for: period)
                    let value = bucket.map { "\($0.shownUsedPct)" } ?? "—"
                    let prefix = period == .current ? "GO " : ""
                    let tone = lane.isGoogleStale ? .ok : bucket?.tone ?? .error
                    return BarToken(text: "\(prefix)\(period.barMark):\(value)", tone: tone)
                })
                continue
            }
            if let n = lane.usedPct {
                groups.append([BarToken(text: "\(lane.key.letter) \(Int(n))", tone: lane.tone)])
            } else {
                groups.append([BarToken(text: "\(lane.key.letter) —", tone: lane.tone)])
            }
        }
        if items.contains(.forwarder), !forwarder.isEmpty { groups.append(forwarder) }
        if items.contains(.egress), !egress.isEmpty { groups.append(egress) }
        if items.contains(.disks) {
            for bit in barDiskBits(disks, hiddenDisks: hiddenDisks) {
                groups.append([BarToken(text: "\(bit.letter) \(bit.pct)", tone: bit.tone)])
            }
        }
        if items.contains(.memory) {
            groups.append([BarToken(text: memory?.barLabel ?? "M —", tone: memory?.tone ?? .empty)])
        }
        if items.contains(.cpu) { groups.append([BarToken(text: cpu.barLabel, tone: cpu.tone)]) }
        if items.contains(.gpu) { groups.append([BarToken(text: gpu.barLabel, tone: gpu.tone)]) }
        return groups
    }

    static func title(from groups: [[BarToken]]) -> String {
        let parts = groups.map { group in
            group.map(\.text).joined(separator: "  ")
        }.filter { !$0.isEmpty }
        return parts.isEmpty ? "QB" : parts.joined(separator: " · ")
    }

    /// D is the hottest visible internal / system volume. E0–E3 are the largest mounted externals.
    static func barDiskBits(
        _ disks: [DiskVolume], hiddenDisks: [DiskVolume] = []
    ) -> [(letter: String, pct: Int, tone: Tone)] {
        var bits: [(letter: String, pct: Int, tone: Tone)] = []
        if let sys = disks.filter({ $0.kind != .external }).max(by: { $0.usedPct < $1.usedPct }) {
            bits.append(("D", Int(sys.usedPct.rounded()), sys.tone))
        }
        let hiddenIDs = Set(hiddenDisks.map(\.id))
        let externals = DiskVolume.numberedExternals(in: disks + hiddenDisks)
        for (disk, letter) in externals.prefix(4) where !hiddenIDs.contains(disk.id) {
            bits.append((letter, Int(disk.usedPct.rounded()), disk.tone))
        }
        return bits
    }
}

struct GrokAuth: Codable, Equatable {
    var access: String
    var refresh: String
    var clientId: String
    var expiresAt: Date

    var isStale: Bool {
        expiresAt.timeIntervalSinceNow < 90
    }

    var canRefresh: Bool {
        !refresh.isEmpty && !clientId.isEmpty
    }
}

struct CodexAuth: Equatable {
    var access: String
    var refresh: String
    var accountId: String
    var expiresAt: Date

    var isStale: Bool {
        expiresAt.timeIntervalSinceNow < 60
    }

    var canRefresh: Bool {
        !refresh.isEmpty
    }
}
