import Darwin
import Foundation
import IOKit

struct ProcessReading: Equatable, Identifiable, Sendable {
    let id: Int32
    let name: String
    let cpuPercent: Double?
    let residentKiB: UInt64

    var cpuLabel: String { cpuPercent.map { String(format: "%.1f%%", $0) } ?? "—" }

    var memoryLabel: String {
        let mib = Double(residentKiB) / 1_024
        return mib >= 1_024 ? String(format: "%.1f GB", mib / 1_024) : String(format: "%.1f MB", mib)
    }
}

struct ProcessRankings: Equatable, Sendable {
    var cpu: [ProcessReading] = []
    var memory: [ProcessReading] = []
    var activeGPU: [String] = []

    init(readings: [ProcessReading] = [], activeGPU: [String] = []) {
        let cpuEntries = readings.compactMap { reading in
            reading.cpuPercent.map { (reading: reading, percent: $0) }
        }
        cpu = cpuEntries.sorted {
            $0.percent == $1.percent ? $0.reading.id < $1.reading.id : $0.percent > $1.percent
        }.prefix(3).map(\.reading)
        memory = Array(readings.sorted {
            $0.residentKiB == $1.residentKiB ? $0.id < $1.id : $0.residentKiB > $1.residentKiB
        }.prefix(3))
        self.activeGPU = activeGPU
    }
}

struct ProcessMonitor: Sendable {
    struct GPUClient: Equatable, Sendable {
        let pid: Int32
        let name: String
        let accumulatedTime: UInt64
    }

    struct NativeUsage: Sendable {
        let start: UInt64
        let cpuTicks: UInt64
        let residentBytes: UInt64

        func cpuPercent(previous: Self?, elapsedTicks: UInt64) -> Double? {
            guard let previous, previous.start == start, cpuTicks >= previous.cpuTicks, elapsedTicks > 0 else { return nil }
            // libproc CPU time and mach_absolute_time use the same Mach tick units.
            return Double(cpuTicks - previous.cpuTicks) / Double(elapsedTicks) * 100
        }
    }

    private var previousClients: [UInt64: GPUClient] = [:]
    private var previousNative: [Int32: NativeUsage] = [:]
    private var previousNativeTime: UInt64?

    mutating func sample() -> ProcessRankings {
        var readings = Self.readProcesses()
        if readings.isEmpty {
            readings = readNativeProcesses()
        } else {
            previousNative = [:]
            previousNativeTime = nil
        }
        let clients = Self.gpuClients()
        let active = Self.activeGPU(previous: previousClients, current: clients, processes: readings)
        previousClients = clients
        return ProcessRankings(readings: readings, activeGPU: active)
    }

    /// Fall back to libproc when the environment cannot launch ps. The first
    /// reading and newly seen processes have RSS immediately and establish a CPU baseline.
    private mutating func readNativeProcesses() -> [ProcessReading] {
        let time = mach_absolute_time()
        let elapsed = previousNativeTime.flatMap { time > $0 ? time - $0 : nil } ?? 0
        let count = proc_listallpids(nil, 0)
        guard count > 0 else {
            previousNative = [:]
            previousNativeTime = nil
            return []
        }

        var pids = [pid_t](repeating: 0, count: Int(count) + 128)
        let found = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        var current: [Int32: NativeUsage] = [:]
        var readings: [ProcessReading] = []
        for pid in pids.prefix(max(0, Int(found))) where pid > 0 {
            guard let usage = Self.nativeUsage(pid: pid) else { continue }
            var command = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard proc_name(pid, &command, UInt32(command.count)) > 0 else { continue }
            let name = command.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
            guard !name.isEmpty else { continue }
            readings.append(ProcessReading(
                id: pid, name: name, cpuPercent: usage.cpuPercent(previous: previousNative[pid], elapsedTicks: elapsed),
                residentKiB: usage.residentBytes / 1_024
            ))
            current[pid] = usage
        }
        previousNative = current
        previousNativeTime = time
        return readings
    }

    private static func nativeUsage(pid: Int32) -> NativeUsage? {
        var info = rusage_info_v0()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        let (ticks, overflow) = info.ri_user_time.addingReportingOverflow(info.ri_system_time)
        guard status == 0, !overflow else { return nil }
        return NativeUsage(start: info.ri_proc_start_abstime, cpuTicks: ticks, residentBytes: info.ri_resident_size)
    }

    static func activeGPU(
        previous: [UInt64: GPUClient], current: [UInt64: GPUClient], processes: [ProcessReading]
    ) -> [String] {
        let names = Dictionary(processes.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let active = current.compactMap { id, client -> String? in
            guard let prior = previous[id], prior.pid == client.pid,
                  client.accumulatedTime > prior.accumulatedTime else { return nil }
            return names[client.pid] ?? client.name
        }
        return Set(active).sorted()
    }

    /// An open GPU client alone says nothing about activity. Only report
    /// clients whose driver-reported accumulated GPU time advanced.
    static func gpuClients() -> [UInt64: GPUClient] {
        var accelerators: io_iterator_t = 0
        guard let match = IOServiceMatching("IOAccelerator"),
              IOServiceGetMatchingServices(kIOMainPortDefault, match, &accelerators) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(accelerators) }
        var samples: [UInt64: GPUClient] = [:]
        while case let accelerator = IOIteratorNext(accelerators), accelerator != 0 {
            defer { IOObjectRelease(accelerator) }
            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }
            while case let client = IOIteratorNext(clients), client != 0 {
                defer { IOObjectRelease(client) }
                guard IOObjectConformsTo(client, "AGXDeviceUserClient") != 0,
                      let creator = property(client, "IOUserClientCreator") as? String,
                      creator.hasPrefix("pid "), let comma = creator.firstIndex(of: ","),
                      let pid = Int32(creator[..<comma].dropFirst(4)), pid > 0,
                      let usage = property(client, "AppUsage") as? [[String: Any]] else { continue }
                let name = creator[creator.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                let times = usage.compactMap { $0["accumulatedGPUTime"] as? UInt64 }
                guard !times.isEmpty, times.count == usage.count else { continue }
                var total: UInt64 = 0
                var valid = true
                for time in times {
                    let (sum, overflow) = total.addingReportingOverflow(time)
                    if overflow { valid = false; break }
                    total = sum
                }
                var id: UInt64 = 0
                guard valid, IORegistryEntryGetRegistryEntryID(client, &id) == KERN_SUCCESS else { continue }
                samples[id] = GPUClient(pid: pid, name: name, accumulatedTime: total)
            }
        }
        return samples
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> CFTypeRef? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func parse(_ output: String, excluding excludedPID: Int32? = nil) -> [ProcessReading] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let columns = line.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard columns.count == 4, let pid = Int32(columns[0]), pid > 0, pid != excludedPID,
                  let cpu = Double(columns[1]), cpu.isFinite, cpu >= 0,
                  let rss = UInt64(columns[2]) else { return nil }
            let command = columns[3].trimmingCharacters(in: .whitespaces)
            guard !command.isEmpty else { return nil }
            let name = (command as NSString).lastPathComponent
            return ProcessReading(id: pid, name: name, cpuPercent: cpu, residentKiB: rss)
        }
    }

    /// Called from the utility queue. Drain stdout before waiting for the child.
    static func readProcesses() -> [ProcessReading] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-axo", "pid=,pcpu=,rss=,comm="]
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [] }
            return parse(String(decoding: data, as: UTF8.self), excluding: process.processIdentifier)
        } catch {
            return []
        }
    }
}
