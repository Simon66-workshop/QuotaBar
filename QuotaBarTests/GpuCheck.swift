import Foundation

@main
struct GpuCheck {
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

        let complete = GpuMonitor.parse([
            "Device Utilization %": 42.5,
            "Renderer Utilization %": 40,
            "Tiler Utilization %": 2,
            "In use system memory": UInt64(10_737_418_240),
            "Alloc system memory": UInt64(17_179_869_184),
        ])
        check(complete.totalPercent == 42.5 && complete.rendererPercent == 40 && complete.tilerPercent == 2,
              "parses total, renderer and tiler as percentages")
        check(complete.usedBytes == 10_737_418_240 && complete.allocatedBytes == 17_179_869_184,
              "parses unified GPU memory as 64-bit byte counts")
        check(complete.barLabel == "GPU 43%" && complete.engineLabel == "Renderer 40% · Tiler 2%"
              && complete.memoryLabel == "10.0 GB / 16.0 GB", "formats GPU details and rounds the bar value")

        let missing = GpuMonitor.parse([:])
        check(missing.barLabel == "GPU —" && missing.summary == "GPU Unavailable" && missing.tone == .empty,
              "missing total is neutral and unavailable")
        check(missing.engineLabel == "Renderer — · Tiler —" && missing.memoryLabel == "— / —",
              "missing optional columns display dashes")
        let partial = GpuMonitor.parse(["Renderer Utilization %": 0, "Alloc system memory": UInt64(1_073_741_824)])
        check(partial.barLabel == "GPU —" && partial.engineLabel == "Renderer 0% · Tiler —"
              && partial.memoryLabel == "— / 1.0 GB", "optional readings survive without a total")
        let totalOnly = GpuMonitor.parse(["Device Utilization %": 0])
        check(totalOnly.barLabel == "GPU 0%" && totalOnly.engineLabel == missing.engineLabel
              && totalOnly.memoryLabel == missing.memoryLabel, "total is usable on its own, including zero")

        let clamped = GpuMonitor.parse([
            "Device Utilization %": 130.5,
            "Renderer Utilization %": -5,
            "Tiler Utilization %": 105,
        ])
        check(clamped.totalPercent == 100 && clamped.rendererPercent == 0 && clamped.tilerPercent == 100,
              "clamps each percentage to 0...100")
        let malformed = GpuMonitor.parse([
            "Device Utilization %": "42",
            "Renderer Utilization %": true,
            "Tiler Utilization %": Double.infinity,
            "In use system memory": -1,
            "Alloc system memory": 1.5,
        ])
        check(malformed == missing, "ignores text, booleans, nonfinite percentages and invalid byte counts")

        let live = GpuMonitor.snapshot()
        print("Live sample: \(live.summary) · \(live.engineLabel) · GPU memory (used / allocated) \(live.memoryLabel)")
        print("  device=\(describe(live.totalPercent))%, renderer=\(describe(live.rendererPercent))%, tiler=\(describe(live.tilerPercent))%")
        print("  in use=\(describe(live.usedBytes)) bytes, allocated=\(describe(live.allocatedBytes)) bytes")
        check([live.totalPercent, live.rendererPercent, live.tilerPercent].compactMap { $0 }.allSatisfy {
            (0...100).contains($0)
        }, "reported live percentages are in 0...100")

        print(failures == 0 ? "ok \(checks) GPU checks" : "\(failures) failed of \(checks) GPU checks")
        if failures > 0 { exit(1) }
    }

    private static func describe<T>(_ value: T?) -> String {
        value.map { String(describing: $0) } ?? "—"
    }
}
