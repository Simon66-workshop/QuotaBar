import Darwin
import Foundation
import IOKit

struct IOByteCounters: Equatable, Sendable {
    let received: UInt64
    let sent: UInt64
}

struct IORates: Equatable, Sendable {
    var receive: Double?
    var send: Double?

    static func between<Key>(
        _ previous: [Key: IOByteCounters], _ current: [Key: IOByteCounters], elapsed: TimeInterval
    ) -> Self {
        guard elapsed.isFinite, elapsed > 0, !current.isEmpty, current.keys == previous.keys else { return Self() }
        func rate(_ key: KeyPath<IOByteCounters, UInt64>) -> Double? {
            var bytes = 0.0
            for (id, next) in current {
                guard let before = previous[id], next[keyPath: key] >= before[keyPath: key] else { return nil }
                bytes += Double(next[keyPath: key] - before[keyPath: key])
            }
            let result = bytes / elapsed
            return result.isFinite ? result : nil
        }
        return Self(receive: rate(\.received), send: rate(\.sent))
    }

    static func label(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate >= 0 else { return "—" }
        if rate >= 1_000_000_000 { return String(format: "%.1f GB/s", rate / 1_000_000_000) }
        if rate >= 1_000_000 { return String(format: "%.1f MB/s", rate / 1_000_000) }
        return String(format: "%.1f KB/s", rate / 1_000)
    }

    var diskLabel: String { "读 \(Self.label(receive)) · 写 \(Self.label(send))" }
    var networkLabel: String { "↓ \(Self.label(receive)) · ↑ \(Self.label(send))" }
}

struct SystemIOReading: Equatable, Sendable {
    var diskRates: [String: IORates] = [:]
    var network = IORates()
}

/// Use on a serial utility queue. Disk values are physical-device totals, so
/// APFS volumes sharing a device also share its rates.
struct SystemIOMonitor: Sendable {
    static let expansionPath = "/Volumes/2T扩展盘"

    struct DiskCounters: Sendable {
        var devices: [UInt64: IOByteCounters] = [:]
        var bsdNames: Set<String> = []
    }

    private var previousDisks: [String: DiskCounters] = [:]
    private var previousNetwork: [String: IOByteCounters] = [:]
    private var previousTime: TimeInterval?

    mutating func sample(paths: [String]) -> SystemIOReading {
        let paths = Set(paths + ["/", Self.expansionPath])
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = previousTime.map { now - $0 } ?? 0
        let disks = paths.reduce(into: [String: DiskCounters]()) { result, path in
            if let counters = Self.diskCounters(path: path) { result[path] = counters }
        }
        let network = Self.networkCounters()
        var reading = SystemIOReading()
        for (path, current) in disks {
            reading.diskRates[path] = IORates.between(previousDisks[path]?.devices ?? [:], current.devices, elapsed: elapsed)
        }
        reading.network = IORates.between(previousNetwork, network, elapsed: elapsed)
        previousDisks = disks
        previousNetwork = network
        previousTime = now
        return reading
    }

    static func diskCounters(path: String) -> DiskCounters? {
        var fs = statfs()
        guard statfs(path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let mount = withUnsafeBytes(of: &fs.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // A statfs on an unmounted volume directory can resolve to the system disk.
        guard mount == path else { return nil }
        let source = withUnsafeBytes(of: &fs.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard source.hasPrefix("/dev/disk") else { return nil }
        let bsd = String(source.dropFirst("/dev/".count))
        guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, bsd) else { return DiskCounters() }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard media != 0 else { return DiskCounters() }
        defer { IOObjectRelease(media) }

        var result = DiskCounters()
        var visited = Set<UInt64>()
        var missingStatistics = false
        collectDrivers(from: media, wholeBSD: nil, visited: &visited, result: &result, missingStatistics: &missingStatistics)
        if missingStatistics { result.devices.removeAll() }
        return result
    }

    private static func collectDrivers(
        from entry: io_registry_entry_t, wholeBSD: String?, visited: inout Set<UInt64>,
        result: inout DiskCounters, missingStatistics: inout Bool
    ) {
        var id: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS,
              visited.insert(id).inserted else { return }

        var bsd = wholeBSD
        if IOObjectConformsTo(entry, "IOMedia") != 0, property(entry, "Whole") as? Bool == true {
            bsd = property(entry, "BSD Name") as? String ?? bsd
        }
        if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
            if let bsd { result.bsdNames.insert(bsd) }
            guard let stats = property(entry, "Statistics") as? [String: NSNumber],
                  let read = stats["Bytes (Read)"] ?? stats["BytesRead"],
                  let write = stats["Bytes (Write)"] ?? stats["Bytes (Written)"] ?? stats["BytesWritten"]
            else {
                missingStatistics = true
                return
            }
            result.devices[id] = IOByteCounters(received: read.uint64Value, sent: write.uint64Value)
            return
        }

        var parents: io_iterator_t = 0
        guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(parents) }
        while case let parent = IOIteratorNext(parents), parent != 0 {
            collectDrivers(from: parent, wholeBSD: bsd, visited: &visited, result: &result, missingStatistics: &missingStatistics)
            IOObjectRelease(parent)
        }
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func includesNetworkInterface(name: String, flags: UInt32) -> Bool {
        let required = UInt32(IFF_UP | IFF_RUNNING)
        let suffix = name.dropFirst(2)
        // Physical Ethernet/Wi-Fi (including Thunderbolt members), not their
        // bridge, tunnel, or Apple peer-to-peer virtual interfaces.
        return flags & required == required && flags & UInt32(IFF_LOOPBACK) == 0
            && name.hasPrefix("en") && !suffix.isEmpty && suffix.utf8.allSatisfy { (48...57).contains($0) }
    }

    static func networkCounters() -> [String: IOByteCounters] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let head else { return [:] }
        defer { freeifaddrs(head) }

        var counters: [String: IOByteCounters] = [:]
        var node: UnsafeMutablePointer<ifaddrs>? = head
        while let current = node {
            let interface = current.pointee
            node = interface.ifa_next
            guard interface.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK),
                  let data = interface.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            let name = String(cString: interface.ifa_name)
            guard includesNetworkInterface(name: name, flags: interface.ifa_flags) else { continue }
            counters[name] = IOByteCounters(received: UInt64(data.pointee.ifi_ibytes), sent: UInt64(data.pointee.ifi_obytes))
        }
        return counters
    }
}
