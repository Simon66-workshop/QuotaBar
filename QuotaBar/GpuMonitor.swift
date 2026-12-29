import Foundation
import IOKit

enum GpuMonitor {
    static func snapshot(previous: GpuUsage = GpuUsage()) -> GpuUsage {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching("IOAccelerator"),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return GpuUsage()
        }
        defer { IOObjectRelease(iterator) }

        var busiest = GpuUsage()
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let statistics = IORegistryEntryCreateCFProperty(
                service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0
            )?.takeRetainedValue() as? [String: Any] else { continue }

            let sample = parse(statistics)
            // Keep all details from the same accelerator. A partial reading
            // is useful when no accelerator reports its total utilization.
            if busiest == GpuUsage() || (sample.totalPercent ?? -1) > (busiest.totalPercent ?? -1) {
                busiest = sample
            }
        }
        if let current = busiest.totalPercent {
            busiest.tone = CpuUsage.tone(current: current, previous: previous.totalPercent)
        }
        return busiest
    }

    static func parse(_ statistics: [String: Any]) -> GpuUsage {
        func number(_ key: String) -> NSNumber? {
            guard let value = statistics[key] as? NSNumber,
                  CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value
        }

        func percent(_ key: String) -> Double? {
            guard let value = number(key)?.doubleValue, value.isFinite else { return nil }
            return min(100, max(0, value))
        }

        return GpuUsage(
            totalPercent: percent("Device Utilization %"),
            rendererPercent: percent("Renderer Utilization %"),
            tilerPercent: percent("Tiler Utilization %"),
            usedBytes: number("In use system memory") as? UInt64,
            allocatedBytes: number("Alloc system memory") as? UInt64
        )
    }
}
