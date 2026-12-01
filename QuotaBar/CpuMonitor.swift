import Foundation
#if os(macOS)
import Darwin
import IOKit

struct CpuMonitor {
    struct Ticks {
        let user: UInt32
        let system: UInt32
        let idle: UInt32
        let nice: UInt32

        func delta(since previous: Ticks) -> (busy: UInt64, total: UInt64) {
            // Mach exposes 32-bit counters. Subtract before widening so wrap is safe.
            let busy = UInt64(user &- previous.user) + UInt64(system &- previous.system)
            return (busy, busy + UInt64(idle &- previous.idle) + UInt64(nice &- previous.nice))
        }
    }

    private var previousTicks: [Ticks]?
    private var previousPercent: Double?
    private var topology = CpuTopology()

    mutating func sample() -> CpuUsage {
        let ticks = Self.processorInfo(
            flavor: PROCESSOR_CPU_LOAD_INFO, wordsPerCPU: Int(CPU_STATE_MAX)
        ) { row in
            Ticks(
                user: UInt32(bitPattern: row[Int(CPU_STATE_USER)]),
                system: UInt32(bitPattern: row[Int(CPU_STATE_SYSTEM)]),
                idle: UInt32(bitPattern: row[Int(CPU_STATE_IDLE)]),
                nice: UInt32(bitPattern: row[Int(CPU_STATE_NICE)])
            )
        }
        return update(ticks: ticks)
    }

    mutating func update(ticks: [Ticks]?) -> CpuUsage {
        let previous = previousTicks
        let lastPercent = previousPercent
        previousTicks = ticks
        previousPercent = nil

        guard let ticks, !ticks.isEmpty else { return CpuUsage(topology: topology) }
        if topology.logicalCount != ticks.count {
            topology = Self.readTopology(logical: ticks.count)
        }
        guard let previous, previous.count == ticks.count else { return CpuUsage(topology: topology) }

        var busy: UInt64 = 0
        var total: UInt64 = 0
        let percentages = zip(ticks, previous).map { current, previous -> Int? in
            let delta = current.delta(since: previous)
            busy += delta.busy
            total += delta.total
            guard delta.total > 0 else { return nil }
            return Int((Double(delta.busy) / Double(delta.total) * 100).rounded())
        }
        guard total > 0 else { return CpuUsage(topology: topology) }

        let percent = Double(busy) / Double(total) * 100
        previousPercent = percent
        return CpuUsage(
            topology: topology,
            totalPercent: Int(percent.rounded()),
            corePercentages: percentages,
            tone: CpuUsage.tone(current: percent, previous: lastPercent)
        )
    }

    private static func processorInfo<T>(
        flavor: processor_flavor_t, wordsPerCPU: Int, readRow: (UnsafePointer<integer_t>) -> T
    ) -> [T]? {
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var processors: natural_t = 0
        var data: processor_info_array_t?
        var words: mach_msg_type_number_t = 0
        guard host_processor_info(host, flavor, &processors, &data, &words) == KERN_SUCCESS,
              let data else { return nil }
        defer {
            vm_deallocate(
                mach_task_self_, vm_address_t(UInt(bitPattern: data)),
                vm_size_t(words) * vm_size_t(MemoryLayout<integer_t>.stride)
            )
        }
        guard processors > 0, Int(words) == Int(processors) * wordsPerCPU else { return nil }
        return (0..<Int(processors)).map { readRow(data.advanced(by: $0 * wordsPerCPU)) }
    }

    private static func readTopology(logical: Int) -> CpuTopology {
        let single = CpuTopology.singleGroup(logical: logical, physical: sysctlInt("hw.physicalcpu"))
        guard sysctlInt("hw.ncpu") == logical else { return single }
        #if arch(arm64)
        guard let count = sysctlInt("hw.nperflevels"), (2...3).contains(count) else { return single }
        let levels = (0..<count).compactMap { level -> (kind: CpuTopology.Kind, physical: Int, logical: Int)? in
            let prefix = "hw.perflevel\(level)"
            guard let name = sysctlString("\(prefix).name"),
                  let kind = CpuTopology.Kind(rawValue: name),
                  let physical = sysctlInt("\(prefix).physicalcpu"),
                  let logical = sysctlInt("\(prefix).logicalcpu") else { return nil }
            return (kind, physical, logical)
        }
        guard levels.count == count else { return single }

        // BASIC_INFO and CPU_LOAD_INFO enumerate the same Mach processor array.
        // Match by slot ID because cluster types can be interleaved across dies.
        let words = MemoryLayout<processor_basic_info_data_t>.stride / MemoryLayout<integer_t>.stride
        guard let slots = processorInfo(flavor: PROCESSOR_BASIC_INFO, wordsPerCPU: words, readRow: {
            Int(UnsafeRawPointer($0).load(as: processor_basic_info_data_t.self).slot_num)
        }), slots.count == logical, Set(slots).count == logical else { return single }
        let markers = registryCoreMarkers()
        return CpuTopology.grouped(levels: levels, markers: slots.map { markers[$0] ?? "" }) ?? single
        #else
        return single
        #endif
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }

    #if arch(arm64)
    private static func sysctlString(_ name: String) -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        var size = bytes.count
        guard sysctlbyname(name, &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }

    private static func registryCoreMarkers() -> [Int: String] {
        let parent = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus")
        guard parent != 0 else { return [:] }
        defer { IOObjectRelease(parent) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(parent, kIODeviceTreePlane, &iterator) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(iterator) }

        var markers: [Int: String] = [:]
        while case let child = IOIteratorNext(iterator), child != 0 {
            defer { IOObjectRelease(child) }
            guard let id = IORegistryEntryCreateCFProperty(child, "logical-cpu-id" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber,
                  let marker = IORegistryEntryCreateCFProperty(child, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Data else { continue }
            markers[id.intValue] = String(decoding: marker.prefix { $0 != 0 }, as: UTF8.self)
        }
        return markers
    }
    #endif
}
#endif
