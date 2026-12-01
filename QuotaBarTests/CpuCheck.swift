import Darwin
import Foundation

@main
struct CpuCheck {
    static func sysctlCount(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0, size == MemoryLayout<Int32>.size else { return nil }
        return Int(value)
    }

    static func main() {
        var checks = 0
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition {
                failures += 1
                fputs("FAIL \(message)\n", stderr)
            }
        }

        var monitor = CpuMonitor()
        let first = monitor.sample()
        let logical = sysctlCount("hw.ncpu")
        let levels = sysctlCount("hw.nperflevels")
        print("hw.ncpu=\(logical ?? -1), hw.nperflevels=\(levels ?? -1)")
        print("First sample: \(first.barLabel) · \(first.summary)")
        check(first.totalPercent == nil && first.barLabel == "CPU —", "first sample only primes the tick baseline")
        check(first.topology.logicalCount > 0 && first.topology.logicalCount == logical,
              "Mach logical count matches hw.ncpu")
        if let levels, (2...3).contains(levels) {
            let physical = (0..<levels).map { sysctlCount("hw.perflevel\($0).physicalcpu") }
            let logical = (0..<levels).map { sysctlCount("hw.perflevel\($0).logicalcpu") }
            print("sysctl levels: physical \(physical.compactMap { $0 }), logical \(logical.compactMap { $0 })")
            check(first.topology.groups.map(\.coreCount) == physical, "grouped physical counts match sysctl")
            check(first.topology.groups.map { Optional($0.indices.count) } == logical, "grouped logical counts match sysctl")
        } else {
            check(first.topology.groups.map(\.kind) == [.all], "single-level CPU uses one group")
            check(first.topology.groups.first?.coreCount == sysctlCount("hw.physicalcpu"),
                  "physical count matches hw.physicalcpu")
        }

        func checkSample(_ sample: CpuUsage, label: String) {
            print("\(label): \(sample.summary)")
            check(sample.totalPercent.map { (0...100).contains($0) } == true, "\(label) total is in 0...100")
            check(sample.corePercentages.count == logical, "\(label) has one reading per Mach slot")
            let percentages = sample.corePercentages.compactMap { $0 }
            check(!percentages.isEmpty && percentages.allSatisfy { (0...100).contains($0) },
                  "\(label) per-core readings are in 0...100")
            check(sample.topology == first.topology, "\(label) retains runtime topology")
            for group in sample.topology.groups {
                let values = group.indices.map { sample.corePercent(at: $0).map { "\($0)%" } ?? "—" }
                print("  \(group.kind.rawValue) [Mach indices \(group.indices)]: \(values.joined(separator: " "))")
            }
            if let averages = sample.averageLine { print("  \(averages)") }
        }
        Thread.sleep(forTimeInterval: 0.5)
        checkSample(monitor.sample(), label: "Second sample")

        let failed = monitor.update(ticks: nil)
        check(failed.barLabel == "CPU —" && failed.summary.contains("Unavailable") && failed.averageLine == nil,
              "failed Mach read clears the displayed percentages")
        check(failed.topology == first.topology, "failed Mach read retains the validated topology")
        check(monitor.sample().totalPercent == nil, "first read after failure primes a fresh baseline")
        Thread.sleep(forTimeInterval: 0.5)
        checkSample(monitor.sample(), label: "Recovered sample")

        let initial = CpuMonitor.Ticks(user: UInt32.max - 1, system: 10, idle: 100, nice: 5)
        let updated = CpuMonitor.Ticks(user: 2, system: 13, idle: 110, nice: 8)
        let wrapped = updated.delta(since: initial)
        check(wrapped.busy == 7 && wrapped.total == 20, "tick delta handles wrap and includes nice in the denominator")

        var synthetic = CpuMonitor()
        let zero = CpuMonitor.Ticks(user: 0, system: 0, idle: 0, nice: 0)
        _ = synthetic.update(ticks: [zero, zero, zero])
        let busy = CpuMonitor.Ticks(user: 8, system: 2, idle: 0, nice: 0)
        let idle = CpuMonitor.Ticks(user: 0, system: 0, idle: 30, nice: 0)
        let weighted = synthetic.update(ticks: [busy, idle, zero])
        check(weighted.totalPercent == 25 && weighted.corePercentages == [100, 0, nil],
              "total weights by elapsed ticks and a core without a delta stays unavailable")
        check(synthetic.update(ticks: [busy, idle, zero]).barLabel == "CPU —", "zero total tick delta is unavailable")
        check(synthetic.update(ticks: [busy]).barLabel == "CPU —", "changed Mach slot count primes a fresh baseline")

        print(failures == 0 ? "ok \(checks) CPU checks" : "\(failures) failed of \(checks) CPU checks")
        if failures > 0 { exit(1) }
    }
}
