import Darwin
import Foundation

@main
struct EgressLogCheck {
    private static let files = FileManager.default
    private static let now = ISO8601DateFormatter().date(from: "2026-12-30T11:20:05Z")!

    static func main() async throws {
        let work = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try await changesAndRetention(in: work)
        try await replacementAfterRetentionCheck(in: work)
        try await appendAfterQuarantineCheck(in: work)
        try await lockedQuarantine(in: work)
        try await lockedAppend(in: work)
        try await unavailableVolume(in: work)
        try await symlinkDirectory(in: work)
    }

    private static func changesAndRetention(in work: URL) async throws {
        let volume = work.appendingPathComponent("mounted", isDirectory: true)
        let directory = logDirectory(in: volume)
        try files.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let old = directory.appendingPathComponent("egress-other-host-2026-11-01.log")
        let recent = directory.appendingPathComponent("egress-other-host-2026-12-28.log")
        let oldQuarantine = directory.appendingPathComponent("egress-.retention-11111111-1111-1111-1111-111111111111.log")
        let recentQuarantine = directory.appendingPathComponent("egress-.retention-22222222-2222-2222-2222-222222222222.log")
        let unrelated = directory.appendingPathComponent("archive.log")
        let wrongSuffix = directory.appendingPathComponent("egress-archive.txt")
        let link = directory.appendingPathComponent("egress-symlink.log")
        let oldDirectory = directory.appendingPathComponent("egress-directory.log", isDirectory: true)
        for url in [old, recent, oldQuarantine, recentQuarantine, unrelated, wrongSuffix] { try Data().write(to: url) }
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)
        try files.createDirectory(at: oldDirectory, withIntermediateDirectories: false)
        for url in [old, oldQuarantine, unrelated, wrongSuffix, oldDirectory] {
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 86_400)], ofItemAtPath: url.path)
        }
        for url in [recent, recentQuarantine] {
            try files.setAttributes([.modificationDate: now.addingTimeInterval(-2 * 86_400)], ofItemAtPath: url.path)
        }

        let log = EgressStatusLog(volume: volume, hostname: "../Studio/../Local",
                                  timeZone: TimeZone(identifier: "America/New_York")!, isMounted: { _, _ in true })
        let first = sample()
        log.record(EgressSample(), expectedIP: "", at: now, uptime: 10)
        let beforeCheck = await log.finderTarget(at: now)
        precondition(beforeCheck == .directory(directory), "Pending probe must not create a log")
        precondition(files.fileExists(atPath: old.path), "Opening Finder target must be read-only")
        log.record(first, expectedIP: "192.0.2.10", at: now, uptime: 100)
        log.record(first, expectedIP: "192.0.2.10", at: now.addingTimeInterval(300), uptime: 400)
        log.record(sample(proxy: .unknown), expectedIP: "192.0.2.10", at: now.addingTimeInterval(754), uptime: 854)
        log.record(first, expectedIP: "192.0.2.10", at: now.addingTimeInterval(774), uptime: 874)
        // Changing the expected IP reevaluates the same probe.
        log.record(first, expectedIP: "192.0.2.11", at: now.addingTimeInterval(784), uptime: 884)
        log.record(first, expectedIP: "192.0.2.10", at: now.addingTimeInterval(794), uptime: 894)
        log.record(sample(ip: "192.0.2.12"), expectedIP: "", at: now.addingTimeInterval(804), uptime: 904)
        log.record(sample(ip: "192.0.2.12", country: "CA"), expectedIP: "", at: now.addingTimeInterval(814), uptime: 914)
        log.record(sample(ip: "192.0.2.12", country: "CA"), expectedIP: "secret\nforged",
                   at: now.addingTimeInterval(824), uptime: 924)

        let focus = await log.finderTarget(at: now)
        guard case .file(let file) = focus else { preconditionFailure("Finder must select today's file") }
        precondition(file.deletingLastPathComponent().path == directory.path)
        precondition(file.lastPathComponent == "egress-Studio----Local-2026-12-30.log", "Unsafe hostname characters")
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        precondition(lines.count == 8, "Exactly one line per change")
        precondition(lines[0].hasPrefix("2026-12-30 06:20:05 EST | Studio----Local | 启动首次探测 → 健康"))
        precondition(lines[0].contains("上一状态持续 — | 代理 127.0.0.1:1082 可达 | 当前 IP 192.0.2.10 | 地区 US | 预期 IP 192.0.2.10"))
        precondition(lines[1].contains("健康 → 警告 · 查询失败或超时 | 上一状态持续 12m 34s | 代理 127.0.0.1:1082 未知"))
        precondition(lines[2].contains("警告 · 查询失败或超时 → 健康 | 上一状态持续 0m 20s"))
        precondition(lines[3].contains("健康 → 异常 · 出口 IP 不符") && lines[3].hasSuffix("预期 IP 192.0.2.11"))
        precondition(lines[4].contains("异常 · 出口 IP 不符 → 健康"))
        precondition(lines[5].contains("健康 · 出口 IP/地区变化") && lines[5].contains("当前 IP 192.0.2.12 | 地区 US"))
        precondition(lines[6].contains("健康 · 出口 IP/地区变化") && lines[6].contains("当前 IP 192.0.2.12 | 地区 CA"))
        precondition(lines[7].contains("上一状态持续 0m 30s") && lines[7].hasSuffix("预期 IP 无效"))
        let directoryMode = try files.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int
        let fileMode = try files.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        precondition(directoryMode == 0o700 && fileMode == 0o600)

        precondition(!files.fileExists(atPath: old.path), "Expired egress log must be removed")
        precondition(!files.fileExists(atPath: oldQuarantine.path), "Expired quarantine file must be removed")
        for url in [recent, recentQuarantine, unrelated, wrongSuffix, link, oldDirectory] {
            precondition(files.fileExists(atPath: url.path), "Unexpected removal of \(url.lastPathComponent)")
        }
        let tomorrow = now.addingTimeInterval(86_400)
        let tomorrowTarget = await log.finderTarget(at: tomorrow)
        precondition(tomorrowTarget == .directory(directory), "Finder should fall back to the folder on a new day")
        log.record(first, expectedIP: "", at: tomorrow, uptime: 90_000)
        let rolloverTarget = await log.finderTarget(at: tomorrow)
        guard case .file(let rollover) = rolloverTarget else { preconditionFailure("No daily rollover file") }
        precondition(rollover.lastPathComponent.hasSuffix("-2026-12-31.log"))
        print("EGRESS_LOG_CHANGES=PASS · startup, transitions, deduplication, duration, IP, country, local date, Finder target")
        print("EGRESS_LOG_RETENTION=PASS · only expired regular egress logs removed")
    }

    private static func replacementAfterRetentionCheck(in work: URL) async throws {
        let volume = work.appendingPathComponent("replacement-race", isDirectory: true)
        let directory = logDirectory(in: volume)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let candidate = directory.appendingPathComponent("egress-replaced.log")
        let staged = directory.appendingPathComponent("staged-replacement")
        let fresh = Data("replacement log".utf8)
        try Data("expired log".utf8).write(to: candidate)
        try fresh.write(to: staged)
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 86_400)], ofItemAtPath: candidate.path)
        try files.setAttributes([.modificationDate: now], ofItemAtPath: staged.path)

        let log = EgressStatusLog(volume: volume, hostname: "Studio", isMounted: { _, _ in true },
                                  onExpiredCandidate: { name in
            guard name == candidate.lastPathComponent else { return }
            precondition(rename(staged.path, candidate.path) == 0, "Could not replace the candidate")
        })
        log.record(sample(), expectedIP: "", at: now)
        _ = await log.finderTarget(at: now)

        precondition(!files.fileExists(atPath: staged.path), "Replacement must happen after the initial expiry check")
        precondition((try? Data(contentsOf: candidate)) == fresh, "Cleanup must preserve the fresh replacement")
        print("EGRESS_LOG_RETENTION_REPLACEMENT=PASS · a fresh same-name replacement survives cleanup")
    }

    private static func appendAfterQuarantineCheck(in work: URL) async throws {
        let expired = now.addingTimeInterval(-31 * 86_400)
        for writeTime in [now, expired] {
            let volume = work.appendingPathComponent("append-race-\(Int(writeTime.timeIntervalSince1970))", isDirectory: true)
            let directory = logDirectory(in: volume)
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let candidate = directory.appendingPathComponent("egress-expired.log")
            try Data("expired log\n".utf8).write(to: candidate)
            try files.setAttributes([.modificationDate: expired], ofItemAtPath: candidate.path)
            let writer = open(candidate.path, O_WRONLY | O_APPEND | O_CLOEXEC)
            precondition(writer >= 0)
            defer { close(writer) }
            let appended = Data("concurrent append\n".utf8)

            let log = EgressStatusLog(volume: volume, hostname: "Studio", isMounted: { _, _ in true },
                                      onQuarantinedCandidate: { name in
                guard name == candidate.lastPathComponent else { return }
                precondition(!files.fileExists(atPath: candidate.path), "Candidate must already be isolated")
                precondition(flock(writer, LOCK_EX | LOCK_NB) == 0)
                defer { _ = flock(writer, LOCK_UN) }
                let count = appended.withUnsafeBytes { Darwin.write(writer, $0.baseAddress, $0.count) }
                precondition(count == appended.count)
                // Also exercise a size change with an unchanged, still-expired mtime.
                let time = timespec(tv_sec: Int(writeTime.timeIntervalSince1970), tv_nsec: 0)
                precondition(futimens(writer, [time, time]) == 0)
            })
            log.record(sample(), expectedIP: "", at: now)
            _ = await log.finderTarget(at: now)

            guard (try? Data(contentsOf: candidate)) == Data("expired log\n".utf8) + appended else {
                print("EGRESS_LOG_RETENTION_APPEND=FAIL · cleanup lost a log appended through an already-open descriptor")
                exit(EXIT_FAILURE)
            }
        }
        print("EGRESS_LOG_RETENTION_APPEND=PASS · pre-opened descriptor appends survive with fresh or unchanged expired mtime")
    }

    private static func lockedQuarantine(in work: URL) async throws {
        let volume = work.appendingPathComponent("locked-quarantine", isDirectory: true)
        let directory = logDirectory(in: volume)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let candidate = directory.appendingPathComponent("egress-locked.log")
        let original = Data("locked expired log\n".utf8)
        let replacement = Data("replacement log\n".utf8)
        try original.write(to: candidate)
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-31 * 86_400)], ofItemAtPath: candidate.path)
        let writer = open(candidate.path, O_WRONLY | O_APPEND | O_CLOEXEC)
        precondition(writer >= 0)
        defer { close(writer) }
        precondition(flock(writer, LOCK_EX | LOCK_NB) == 0)

        let log = EgressStatusLog(volume: volume, hostname: "Studio", isMounted: { _, _ in true },
                                  onQuarantinedCandidate: { name in
            guard name == candidate.lastPathComponent else { return }
            precondition(!files.fileExists(atPath: candidate.path), "Candidate must already be isolated")
            try! replacement.write(to: candidate, options: .withoutOverwriting)
        })
        log.record(sample(), expectedIP: "", at: now)
        _ = await log.finderTarget(at: now)

        precondition((try? Data(contentsOf: candidate)) == replacement, "Restoring a locked log must not overwrite a replacement")
        let quarantines = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("egress-.retention-") }
        precondition(quarantines.count == 1 && (try? Data(contentsOf: quarantines[0])) == original,
                     "Cleanup must retain a locked log when the original name is occupied")
        print("EGRESS_LOG_RETENTION_LOCK=PASS · lock contention leaves a quarantine when the original name is occupied")
    }

    private static func lockedAppend(in work: URL) async throws {
        let volume = work.appendingPathComponent("locked-append", isDirectory: true)
        try files.createDirectory(at: volume, withIntermediateDirectories: false)
        let log = EgressStatusLog(volume: volume, hostname: "Studio", isMounted: { _, _ in true })
        log.record(sample(), expectedIP: "", at: now, uptime: 10)
        guard case .file(let file) = await log.finderTarget(at: now) else {
            preconditionFailure("Expected the daily log")
        }
        let initial = try Data(contentsOf: file)
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
        precondition(descriptor >= 0)
        defer { close(descriptor) }
        precondition(flock(descriptor, LOCK_EX | LOCK_NB) == 0)

        log.record(sample(ip: "192.0.2.11"), expectedIP: "", at: now, uptime: 20)
        _ = await log.finderTarget(at: now)
        precondition((try? Data(contentsOf: file)) == initial, "Append must skip a log locked by another descriptor")

        precondition(flock(descriptor, LOCK_UN) == 0)
        log.record(sample(ip: "192.0.2.12"), expectedIP: "", at: now, uptime: 30)
        _ = await log.finderTarget(at: now)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        precondition(lines.count == 2 && lines[1].contains("当前 IP 192.0.2.12"))
        print("EGRESS_LOG_APPEND_LOCK=PASS · the app skips a locked log and can write after the lock is released")
    }

    private static func unavailableVolume(in work: URL) async throws {
        let volume = work.appendingPathComponent("unmounted", isDirectory: true)
        try files.createDirectory(at: volume, withIntermediateDirectories: false)
        // Use the real mount check on a plain directory that already exists.
        let log = EgressStatusLog(volume: volume, hostname: "Studio")
        log.record(sample(), expectedIP: "", at: now)
        let empty = await log.finderTarget(at: now)
        let contents = try files.contentsOfDirectory(atPath: volume.path)
        precondition(empty == nil && contents.isEmpty)
        let directory = logDirectory(in: volume)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        log.record(sample(ip: "192.0.2.22"), expectedIP: "", at: now)
        let populated = await log.finderTarget(at: now)
        let logs = try files.contentsOfDirectory(atPath: directory.path)
        precondition(populated == nil && logs.isEmpty)
        print("EGRESS_LOG_UNMOUNTED=PASS · mount-point impostor rejected with and without an existing log directory")
    }

    private static func symlinkDirectory(in work: URL) async throws {
        let volume = work.appendingPathComponent("mounted-with-link", isDirectory: true)
        let directory = logDirectory(in: volume)
        try files.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outside = work.appendingPathComponent("outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: directory, withDestinationURL: outside)
        let log = EgressStatusLog(volume: volume, hostname: "Studio", isMounted: { _, _ in true })
        log.record(sample(), expectedIP: "", at: now)
        let target = await log.finderTarget(at: now)
        let contents = try files.contentsOfDirectory(atPath: outside.path)
        precondition(target == nil && contents.isEmpty)
        print("EGRESS_LOG_SYMLINK=PASS · directory link rejected")
    }

    private static func logDirectory(in volume: URL) -> URL {
        volume.appendingPathComponent("Agent文件", isDirectory: true)
            .appendingPathComponent("QuotaBar日志", isDirectory: true)
    }

    private static func sample(ip: String = "192.0.2.10", country: String = "US", proxy: EgressSample.Proxy = .reachable) -> EgressSample {
        let location = EgressLocation.trace(Data("ip=\(ip)\nloc=\(country)".utf8))
        return EgressSample(location: location, proxy: proxy, checkedAt: now)
    }
}
