import Darwin
import Foundation

final class EgressStatusLog: @unchecked Sendable {
    enum FinderTarget: Equatable, Sendable {
        case file(URL)
        case directory(URL)
    }

    private struct Reading: Equatable {
        let health: EgressHealth
        let ip: String?
        let country: String?
    }

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let parentName = "Agent文件"
    private static let directoryName = "QuotaBar日志"
    private static let retention: TimeInterval = 30 * 24 * 60 * 60

    private let volume: URL
    private let host: String
    private let timeZone: TimeZone
    private let isMounted: @Sendable (Int32, String) -> Bool
    private let onExpiredCandidate: (@Sendable (String) -> Void)?
    private let onQuarantinedCandidate: (@Sendable (String) -> Void)?
    private let queue = DispatchQueue(label: "app.quotabar.egress-log", qos: .utility)
    // Access mutable state only on the serial queue.
    private var previous: Reading?
    private var healthSince: TimeInterval = 0
    private var lastCleanupDay: String?

    init(
        volume: URL = URL(fileURLWithPath: "/Volumes/2T扩展盘", isDirectory: true),
        hostname: String = ProcessInfo.processInfo.hostName,
        timeZone: TimeZone = .autoupdatingCurrent,
        isMounted: @escaping @Sendable (Int32, String) -> Bool = { EgressStatusLog.isMountedVolume($0, at: $1) },
        onExpiredCandidate: (@Sendable (String) -> Void)? = nil,
        onQuarantinedCandidate: (@Sendable (String) -> Void)? = nil
    ) {
        self.volume = volume
        self.timeZone = timeZone
        self.isMounted = isMounted
        self.onExpiredCandidate = onExpiredCandidate
        self.onQuarantinedCandidate = onQuarantinedCandidate
        let safe = String(hostname.utf8.prefix(128).map { byte in
            switch byte {
            case 45, 95, 48...57, 65...90, 97...122: Character(UnicodeScalar(byte))
            default: "-"
            }
        }).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        host = safe.isEmpty ? "unknown-host" : safe
    }

    func record(
        _ sample: EgressSample, expectedIP: String, at date: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let health = sample.health(expectedIP: expectedIP)
        guard health != .pending else { return }
        queue.async {
            self.record(sample, health: health, expectedIP: expectedIP, date: date, uptime: uptime)
        }
    }

    func finderTarget(at date: Date = Date()) async -> FinderTarget? {
        await withCheckedContinuation { continuation in
            queue.async {
                let target = self.withDirectory(create: false) { directory -> FinderTarget in
                    let url = self.volume.appendingPathComponent(Self.parentName, isDirectory: true)
                        .appendingPathComponent(Self.directoryName, isDirectory: true)
                    let name = self.filename(day: self.format(date, as: "yyyy-MM-dd"))
                    var info = stat()
                    if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                       info.st_mode & S_IFMT == S_IFREG {
                        return .file(url.appendingPathComponent(name, isDirectory: false))
                    }
                    return .directory(url)
                }
                continuation.resume(returning: target)
            }
        }
    }

    private func record(
        _ sample: EgressSample, health: EgressHealth, expectedIP: String, date: Date, uptime: TimeInterval
    ) {
        let current = Reading(health: health, ip: sample.location?.ip, country: sample.location?.country)
        let prior = previous
        let elapsed = max(0, Int(uptime - healthSince))
        if prior?.health != health { healthSince = uptime }
        previous = current

        let changed = prior != current
        let day = format(date, as: "yyyy-MM-dd")
        guard changed || lastCleanupDay != day else { return }
        withDirectory(create: changed) { directory in
            if lastCleanupDay != day, removeExpiredLogs(in: directory, now: date) {
                lastCleanupDay = day
            }
            guard changed else { return }
            let transition: String
            if let prior {
                transition = prior.health == health
                    ? "\(health.label) · 出口 IP/地区变化"
                    : "\(prior.health.label) → \(health.label)"
            } else {
                transition = "启动首次探测 → \(health.label)"
            }
            let duration = prior == nil ? "—" : "\(elapsed / 60)m \(elapsed % 60)s"
            let proxy = switch sample.proxy {
            case .reachable: "可达"
            case .unreachable: "不可达"
            case .unknown: "未知"
            }
            let expected = expectedIP.isEmpty ? "—" : (EgressLocation.validIP(expectedIP) ?? "无效")
            let timestamp = format(date, as: "yyyy-MM-dd HH:mm:ss z")
            let line = "\(timestamp) | \(host) | \(transition) | 上一状态持续 \(duration)"
                + " | 代理 \(EgressMonitor.proxyAddress) \(proxy)"
                + " | 当前 IP \(current.ip ?? "—") | 地区 \(current.country ?? "—") | 预期 IP \(expected)\n"
            append(line, to: filename(day: day), in: directory)
        }
    }

    private static func isMountedVolume(_ descriptor: Int32, at path: String) -> Bool {
        var fs = statfs()
        guard fstatfs(descriptor, &fs) == 0 else { return false }
        return withUnsafeBytes(of: fs.f_mntonname) { bytes in
            bytes.prefix { $0 != 0 }.elementsEqual(path.utf8)
        }
    }

    // Keep all writes relative to verified descriptors so an eject or a symlink cannot
    // redirect them to a directory on the system volume.
    private func withDirectory<T>(create: Bool, _ body: (Int32) -> T) -> T? {
        let root = open(volume.path, Self.directoryFlags)
        guard root >= 0 else { return nil }
        defer { close(root) }
        var info = stat()
        guard isMounted(root, volume.path), fstat(root, &info) == 0 else { return nil }

        let parent = openDirectory(Self.parentName, in: root, device: info.st_dev, create: create)
        guard parent >= 0 else { return nil }
        defer { close(parent) }
        let directory = openDirectory(Self.directoryName, in: parent, device: info.st_dev, create: create)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        if create { _ = fchmod(directory, 0o700) }
        return body(directory)
    }

    private func openDirectory(_ name: String, in parent: Int32, device: dev_t, create: Bool) -> Int32 {
        var descriptor = openat(parent, name, Self.directoryFlags)
        if descriptor < 0, errno == ENOENT, create {
            guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { return -1 }
            descriptor = openat(parent, name, Self.directoryFlags)
        }
        guard descriptor >= 0 else { return -1 }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == device else {
            close(descriptor)
            return -1
        }
        return descriptor
    }

    private func append(_ line: String, to name: String, in directory: Int32) {
        let flags = O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let descriptor = openat(directory, name, flags, 0o600)
        guard descriptor >= 0 else { return }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { _ = flock(descriptor, LOCK_UN) }
        var info = stat()
        var parent = stat()
        // A cleaner may have unlinked this file between openat and flock.
        guard fstat(descriptor, &info) == 0, fstat(directory, &parent) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_dev == parent.st_dev, info.st_nlink == 1
        else { return }
        _ = fchmod(descriptor, 0o600)
        try? FileHandle(fileDescriptor: descriptor).write(contentsOf: Data(line.utf8))
    }

    private func removeExpiredLogs(in directory: Int32, now: Date) -> Bool {
        let copy = dup(directory)
        guard copy >= 0 else { return false }
        guard let entries = fdopendir(copy) else {
            close(copy)
            return false
        }
        defer { closedir(entries) }
        let cutoff = now.timeIntervalSince1970 - Self.retention
        var handled: Set<String> = []
        while true {
            errno = 0
            guard let entry = readdir(entries) else { return errno == 0 }
            let filename = withUnsafeBytes(of: entry.pointee.d_name) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name = filename, name.hasPrefix("egress-"), name.hasSuffix(".log"),
                  !handled.contains(name), expiredLog(name, in: directory, before: cutoff) != nil else { continue }
            onExpiredCandidate?(name)

            // Leftover quarantined logs go through the same type and age checks on later runs.
            let quarantine = "egress-.retention-\(UUID().uuidString).log"
            guard renameatx_np(directory, name, directory, quarantine, UInt32(RENAME_EXCL)) == 0 else { continue }
            // Directory iteration can see entries again after a rename.
            handled.insert(name)
            handled.insert(quarantine)

            // Recheck the entry that was actually moved. The original name can be reused at any time.
            if let snapshot = expiredLog(quarantine, in: directory, before: cutoff) {
                onQuarantinedCandidate?(name)
                if unlinkExpiredLog(quarantine, in: directory, matching: snapshot, before: cutoff) { continue }
            }
            _ = renameatx_np(directory, quarantine, directory, name, UInt32(RENAME_EXCL))
        }
    }

    private func expiredLog(_ name: String, in directory: Int32, before cutoff: TimeInterval) -> stat? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              isExpiredLog(info, before: cutoff) else { return nil }
        return info
    }

    private func unlinkExpiredLog(_ name: String, in directory: Int32, matching snapshot: stat, before cutoff: TimeInterval) -> Bool {
        let descriptor = openat(directory, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
        defer { _ = flock(descriptor, LOCK_UN) }

        var info = stat()
        guard fstat(descriptor, &info) == 0, isExpiredLog(info, before: cutoff),
              info.st_dev == snapshot.st_dev, info.st_ino == snapshot.st_ino,
              info.st_size == snapshot.st_size,
              info.st_mtimespec.tv_sec == snapshot.st_mtimespec.tv_sec,
              info.st_mtimespec.tv_nsec == snapshot.st_mtimespec.tv_nsec else { return false }
        return unlinkat(directory, name, 0) == 0
    }

    private func isExpiredLog(_ info: stat, before cutoff: TimeInterval) -> Bool {
        guard info.st_mode & S_IFMT == S_IFREG else { return false }
        let modified = info.st_mtimespec
        let seconds = Double(modified.tv_sec) + Double(modified.tv_nsec) / 1_000_000_000
        return seconds < cutoff
    }

    private func filename(day: String) -> String { "egress-\(host)-\(day).log" }

    private func format(_ date: Date, as pattern: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
