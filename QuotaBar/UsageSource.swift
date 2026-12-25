/// One usage provider. Next service only if a real local login + quota
/// fetch already exists — no empty shells.
///
/// 1. Add a `LaneKey` case (unique letter + title).
/// 2. Add a `UsageSource` struct and append it to `UsageSources.all`.
/// 3. Paste / device-login form: set `connectTitle` and add a branch in
///    `ConnectCell`. Local-file sources (Cursor, Codex) leave `connectTitle` nil.
///
/// `UsageStore` refreshes Google independently of the other listed sources. Cursor and Grok Bot are not listed:
/// they share the Grok weekly pool, so G is the only figure for that pool.
/// Do not add another ad-hoc fetch.
protocol UsageSource: Sendable {
    var key: LaneKey { get }
    var emptySub: String { get }
    var connectTitle: String? { get }
    func hasSession() -> Bool
    func fetch() async -> Lane
}

extension UsageSource {
    func load() async -> Lane {
        if hasSession() { return await fetch() }
        return .empty(key, sub: emptySub)
    }
}

enum UsageSources {
    static let all: [any UsageSource] = [
        GrokUsageSource(),
        ChatGPTUsageSource(),
        GoogleUsageSource(),
    ]

    static func source(for key: LaneKey) -> (any UsageSource)? {
        all.first(where: { $0.key == key })
    }

    static func emptyLane(_ key: LaneKey) -> Lane {
        .empty(key, sub: source(for: key)?.emptySub ?? "not connected")
    }

    static func loadNonGoogle() async -> [Lane] {
        await withTaskGroup(of: Lane.self) { group in
            for src in all where src.key != .google {
                group.addTask { await src.load() }
            }
            var rows: [Lane] = []
            rows.reserveCapacity(all.count)
            for await lane in group { rows.append(lane) }
            return rows
        }
    }
}

struct GrokUsageSource: UsageSource {
    var key: LaneKey { .grok }
    var emptySub: String { "Weekly SuperGrok Heavy  ·  not connected" }
    var connectTitle: String? { "Grok" }
    func hasSession() -> Bool { TokenReader.hasGrokSession() }
    func fetch() async -> Lane { await UsageClient.fetchGrok() }
}

/// Not in `UsageSources.all`. Cursor usage is the shared Grok pool.
struct CursorUsageSource: UsageSource {
    var key: LaneKey { .cursor }
    var emptySub: String { "Ultra monthly  ·  not connected" }
    var connectTitle: String? { nil }
    func hasSession() -> Bool {
        !(TokenReader.cursorTokenFromLocalApp() ?? "").isEmpty
    }
    func fetch() async -> Lane {
        await UsageClient.fetchCursor(token: TokenReader.cursorTokenFromLocalApp() ?? "")
    }
}

/// Not in `UsageSources.all`. Grok Bot usage is the shared Grok pool.
struct SandUsageSource: UsageSource {
    var key: LaneKey { .bot }
    var emptySub: String { "Sand weekly  ·  needs Cursor" }
    var connectTitle: String? { nil }
    func hasSession() -> Bool {
        !(TokenReader.cursorTokenFromLocalApp() ?? "").isEmpty
    }
    func fetch() async -> Lane {
        await UsageClient.fetchSand(token: TokenReader.cursorTokenFromLocalApp() ?? "")
    }
}

struct ChatGPTUsageSource: UsageSource {
    var key: LaneKey { .gpt }
    var emptySub: String { "ChatGPT / Codex  ·  not connected" }
    var connectTitle: String? { "ChatGPT" }
    func hasSession() -> Bool { TokenReader.hasCodexSession() }
    func fetch() async -> Lane { await UsageClient.fetchChatGPT() }
}

struct GoogleUsageSource: UsageSource {
    var key: LaneKey { .google }
    var emptySub: String { "Official Antigravity /usage · waiting for quota" }
    var connectTitle: String? { nil }
    // Probe the CLI, not auth files. Missing CLI/session shows unavailable GO periods, not a login form.
    func hasSession() -> Bool { true }
    func fetch() async -> Lane { await GoogleUsage.fetch() }
}
