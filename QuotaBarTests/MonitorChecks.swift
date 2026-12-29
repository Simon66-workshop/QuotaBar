import Darwin
import Foundation
import Network

@main
struct MonitorChecks {
    static func main() async {
        if CommandLine.arguments.contains("--live-egress") {
            let result = await EgressMonitor.sample()
            print("LIVE_EGRESS_PROXY=\(result.proxy) · parsed=\(result.location != nil) · region=\(result.location?.country ?? "—")")
            return
        }
        if CommandLine.arguments.contains("--live") {
            live()
            return
        }
        await egress()
        processes()
        io()
        menu()
    }

    private static func egress() async {
        let trace = Data("fl=1\r\nip=198.3.17.32\r\nloc=us\r\ncolo=IAD\r\n".utf8)
        let info = Data(#"{"ip":"2001:db8::1","country":"Ca","region":"Ontario"}"#.utf8)
        let traceLocation = EgressLocation.trace(trace)
        let infoLocation = EgressLocation.ipInfo(info)
        precondition(traceLocation?.ip == "198.3.17.32" && traceLocation?.label == "US · IAD")
        precondition(infoLocation?.ip == "2001:db8::1" && infoLocation?.label == "CA · Ontario")
        precondition(EgressLocation.ipInfo(Data(#"{"ip":"192.0.2.4","country":"US","city":"Ashburn","region":"Virginia"}"#.utf8))?.detail == "Ashburn")
        precondition(EgressLocation.trace(Data("ip=invalid\nloc=US".utf8))?.ip == nil)
        let ipOnly = EgressLocation.trace(Data("ip=192.0.2.1\nloc=unknown".utf8))
        precondition(ipOnly?.ip == "192.0.2.1" && ipOnly?.country == nil)
        precondition(EgressLocation.ipInfo(Data(#"{"ip":"192.0.2.1"}"#.utf8))?.isComplete == false)
        precondition(EgressLocation.ipInfo(Data("invalid response".utf8)) == nil)

        let expected = EgressPreferences.defaultIP(hostnames: ["Simons-Mac-STUDIO.local"])
        precondition(expected == "198.3.17.32")
        precondition(EgressPreferences.defaultIP(hostnames: ["mini1"]) == "198.3.19.125")
        precondition(EgressPreferences.defaultIP(hostnames: ["Workstation", "MiNi1.local"]) == "198.3.19.125")
        precondition(EgressPreferences.defaultIP(hostnames: ["xmini1", "MBP.local"]).isEmpty)

        withDefaults { defaults in
            precondition(EgressPreferences.expectedIP(in: defaults, defaultIP: expected) == expected)
            defaults.set("", forKey: EgressPreferences.expectedIPKey)
            precondition(EgressPreferences.expectedIP(in: defaults, defaultIP: expected).isEmpty)
            defaults.set("192.0.2.1", forKey: EgressPreferences.expectedIPKey)
            precondition(EgressPreferences.expectedIP(in: defaults, defaultIP: expected) == "192.0.2.1")
            defaults.removeObject(forKey: EgressPreferences.expectedIPKey)
            precondition(EgressPreferences.expectedIP(in: defaults, defaultIP: expected) == expected)
        }

        let now = Date(timeIntervalSinceReferenceDate: 1_000)
        let good = EgressSample(location: traceLocation, proxy: .reachable, checkedAt: now)
        precondition(good.health(expectedIP: expected) == .healthy)
        precondition(good.health(expectedIP: "") == .healthy)
        precondition(good.health(expectedIP: "192.0.2.1") == .unexpectedIP)
        let partial = EgressSample(location: ipOnly, proxy: .reachable, checkedAt: now)
        precondition(partial.health(expectedIP: expected) == .unexpectedIP)
        precondition(partial.health(expectedIP: "192.0.2.1") == .transient)
        precondition(partial.health(expectedIP: "") == .transient)
        for country in ["cn", "hK"] {
            let location = EgressLocation.trace(Data("ip=198.3.17.32\nloc=\(country)".utf8))
            let sample = EgressSample(location: location, proxy: .reachable, checkedAt: now)
            precondition(sample.health(expectedIP: expected) == .restrictedCountry)
            precondition(sample.health(expectedIP: "") == .restrictedCountry)
        }
        precondition(EgressSample().health(expectedIP: expected) == .pending)
        for proxy in [EgressSample.Proxy.reachable, .unknown] {
            precondition(EgressSample(proxy: proxy, checkedAt: now).health(expectedIP: expected) == .transient)
        }
        let unavailable = EgressSample(proxy: .unreachable, checkedAt: now)
        precondition(unavailable.health(expectedIP: expected) == .proxyUnavailable)

        for red in [EgressHealth.unexpectedIP, .restrictedCountry, .proxyUnavailable] {
            precondition(red.shouldNotify(at: now, lastAlert: nil))
            precondition(!red.shouldNotify(at: now, lastAlert: now.addingTimeInterval(-899.99)))
            precondition(red.shouldNotify(at: now, lastAlert: now.addingTimeInterval(-900)))
            precondition(!red.shouldNotify(at: now, lastAlert: now.addingTimeInterval(10)))
        }
        for other in [EgressHealth.healthy, .transient, .pending] {
            precondition(!other.shouldNotify(at: now, lastAlert: nil))
        }

        var requested: [EgressMonitor.Endpoint] = []
        let primary = await EgressMonitor.sample(reachability: { .reachable }) {
            requested.append($0)
            return trace
        }
        precondition(primary.location == traceLocation && requested == [.trace])
        requested.removeAll()
        let fallback = await EgressMonitor.sample(reachability: { .reachable }) {
            requested.append($0)
            return $0 == .trace ? nil : info
        }
        precondition(fallback.location == infoLocation && requested == [.trace, .ipInfo])
        let failed = await EgressMonitor.sample(reachability: { .reachable }) { _ in nil }
        precondition(failed.health(expectedIP: expected) == .transient)
        let partialOnly = await EgressMonitor.sample(reachability: { .reachable }) {
            $0 == .trace ? Data("loc=hk".utf8) : nil
        }
        precondition(partialOnly.health(expectedIP: expected) == .restrictedCountry)
        let refused = await EgressMonitor.sample(reachability: { .unreachable }) { _ in
            preconditionFailure("A refused loopback port must stop the probe")
        }
        precondition(refused.health(expectedIP: expected) == .proxyUnavailable)
        var reachability: [EgressSample.Proxy] = [.reachable, .unreachable]
        let disconnected = await EgressMonitor.sample(reachability: { reachability.removeFirst() }) { _ in nil }
        precondition(disconnected.health(expectedIP: expected) == .proxyUnavailable)

        let config = EgressMonitor.configuration()
        let http = config.connectionProxyDictionary
        precondition(http?["HTTPEnable"] as? Int == 1 && http?["HTTPSEnable"] as? Int == 1)
        precondition(http?["HTTPProxy"] as? String == "127.0.0.1" && http?["HTTPSProxy"] as? String == "127.0.0.1")
        precondition(http?["HTTPPort"] as? Int == 1082 && http?["HTTPSPort"] as? Int == 1082)
        precondition(config.proxyConfigurations.count == 1 && !config.proxyConfigurations[0].allowFailover)
        precondition(config.timeoutIntervalForRequest == 8 && config.timeoutIntervalForResource == 8)
        precondition(EgressMonitor.interval == 300)
        print("EGRESS=PASS")
    }

    private static func processes() {
        let readings = ProcessMonitor.parse("""
             7 124.5 1048576 /Applications/Render Tool.app/Contents/MacOS/Render Tool
             8   0.0 4404019 /usr/bin/Memory Heavy
             9  10.0 131072 /bin/service
            10 124.5  10240 helper
            11 998.0      1 ps
            garbage
            -1   0.0     12 /bin/invalid
            13   NaN     12 /bin/invalid
            14   1.0     -1 /bin/invalid
            15  -1.0    556 /bin/invalid
            """, excluding: 11)
        let top = ProcessRankings(readings: readings)
        precondition(readings.count == 4 && readings[0].name == "Render Tool")
        precondition(top.cpu.map(\.id) == [7, 10, 9] && top.memory.map(\.id) == [8, 7, 9])
        precondition(top.cpu[0].cpuLabel == "124.5%" && top.memory[0].memoryLabel == "4.2 GB")
        precondition(top.memory[1].memoryLabel == "1.0 GB" && top.memory[2].memoryLabel == "128.0 MB")
        precondition(ProcessMonitor.parse("").isEmpty)
        let baseline = ProcessMonitor.NativeUsage(start: 1, cpuTicks: 40, residentBytes: 0)
        let next = ProcessMonitor.NativeUsage(start: 1, cpuTicks: 165, residentBytes: 0)
        precondition(next.cpuPercent(previous: baseline, elapsedTicks: 100) == 125)
        precondition(next.cpuPercent(previous: nil, elapsedTicks: 100) == nil)
        precondition(next.cpuPercent(previous: baseline, elapsedTicks: 0) == nil)
        precondition(baseline.cpuPercent(previous: next, elapsedTicks: 100) == nil)
        let replacement = ProcessMonitor.NativeUsage(start: 2, cpuTicks: 165, residentBytes: 0)
        precondition(replacement.cpuPercent(previous: baseline, elapsedTicks: 100) == nil)
        let before = [
            1: ProcessMonitor.GPUClient(pid: 7, name: "Render", accumulatedTime: 20),
            2: ProcessMonitor.GPUClient(pid: 8, name: "Memory Heavy", accumulatedTime: 20),
            3: ProcessMonitor.GPUClient(pid: 9, name: "service", accumulatedTime: 20),
            4: ProcessMonitor.GPUClient(pid: 10, name: "helper", accumulatedTime: 20),
        ] as [UInt64: ProcessMonitor.GPUClient]
        var after = before
        after[1] = .init(pid: 7, name: "Render", accumulatedTime: 21)
        after[2] = .init(pid: 11, name: "Replacement", accumulatedTime: 30)
        after[3] = .init(pid: 9, name: "service", accumulatedTime: 0)
        after[5] = .init(pid: 12, name: "New client", accumulatedTime: 100)
        precondition(ProcessMonitor.activeGPU(previous: before, current: after, processes: readings) == ["Render Tool"])
        print("PROCESSES=PASS")
    }

    private static func io() {
        let before = ["a": IOByteCounters(received: 40, sent: 10),
                      "b": IOByteCounters(received: 60, sent: 10)]
        let after = ["a": IOByteCounters(received: 3_040, sent: 6_000_010),
                     "b": IOByteCounters(received: 3_060, sent: 10)]
        let rates = IORates.between(before, after, elapsed: 3)
        precondition(rates == IORates(receive: 2_000, send: 2_000_000))
        precondition(rates.diskLabel == "读 2.0 KB/s · 写 2.0 MB/s")
        precondition(rates.networkLabel == "↓ 2.0 KB/s · ↑ 2.0 MB/s")
        let reset = IORates.between(after, before, elapsed: 3)
        precondition(reset == IORates())
        let badDirection = ["a": IOByteCounters(received: 0, sent: 10),
                            "b": IOByteCounters(received: 60, sent: 10)]
        precondition(IORates.between(before, badDirection, elapsed: 3) == IORates(receive: nil, send: 0))
        let nearWrap = ["en0": IOByteCounters(received: UInt64(UInt32.max), sent: UInt64.max)]
        let wrapped = ["en0": IOByteCounters(received: 1, sent: 2)]
        precondition(IORates.between(nearWrap, wrapped, elapsed: 3) == IORates())
        for elapsed in [0, -1, .infinity, .nan] {
            precondition(IORates.between(before, after, elapsed: elapsed) == IORates())
        }
        precondition(IORates.between(before, ["a": after["a"]!], elapsed: 3) == IORates())
        precondition(IORates.between(before, before, elapsed: 3) == IORates(receive: 0, send: 0))
        precondition(IORates.label(0) == "0.0 KB/s" && IORates.label(1_500_000_000) == "1.5 GB/s")
        precondition(IORates.label(nil) == "—" && IORates.label(.infinity) == "—")

        let active = UInt32(IFF_RUNNING | IFF_UP)
        precondition(SystemIOMonitor.includesNetworkInterface(name: "en13", flags: active))
        precondition(!SystemIOMonitor.includesNetworkInterface(name: "en0", flags: UInt32(IFF_UP)))
        precondition(!SystemIOMonitor.includesNetworkInterface(name: "en0", flags: active | UInt32(IFF_LOOPBACK)))
        for name in ["lo0", "utun5", "awdl0", "llw0", "bridge0", "anpi0", "en"] {
            precondition(!SystemIOMonitor.includesNetworkInterface(name: name, flags: active))
        }
        print("RATES=PASS")
    }

    private static func menu() {
        withDefaults { defaults in
            precondition(MenuBarItem.enabled(in: defaults) == MenuBarItem.all)
            for item in MenuBarItem.allCases { item.setEnabled(false, in: defaults) }
            precondition(MenuBarItem.enabled(in: defaults).isEmpty)
            MenuBarItem.egress.setEnabled(true, in: defaults)
            precondition(MenuBarItem.enabled(in: defaults) == [.egress])
        }

        let snapshot = Snapshot.assemble([.used(.grok, percent: 20, sub: ""),
                                          .used(.gpt, percent: 30, sub: ""),
                                          .empty(.google, sub: "")])
        let disk = DiskVolume(id: "system", name: "System", path: "/", kind: .internalDrive,
                              totalBytes: 1_000, freeBytes: 500, usedPct: 50, isReadOnly: false,
                              isRoot: true, justChanged: nil, suggestedIgnore: false, ignoreHint: nil)
        let labels: [MenuBarItem: String] = [
            .quotas: "G 20 · O 30", .forwarder: "●  FW", .egress: "●  US", .disks: "D 50",
            .cpu: "CPU 31%", .gpu: "GPU 28%", .memory: "M 50%",
        ]
        func title(_ items: Set<MenuBarItem>) -> String {
            Snapshot.title(from: snapshot.barGroups(
                disks: [disk], memory: .init(usedBytes: 50, totalBytes: 100),
                cpu: .init(totalPercent: 31), gpu: .init(totalPercent: 28), items: items,
                forwarder: [.init(text: "●", tone: .empty), .init(text: "FW", tone: .ok)],
                egress: [.init(text: "●", tone: .ok), .init(text: "US", tone: .ok)]
            ))
        }
        let full = title(MenuBarItem.all)
        for (item, label) in labels {
            precondition(title([item]) == label)
            precondition(full.contains(label))
            precondition(!title(MenuBarItem.all.subtracting([item])).contains(label))
        }
        precondition(title([]) == "QB")
        precondition(snapshot[.grok].label == "20%")
        print("MENU_ITEMS=PASS")
    }

    private static func withDefaults(_ body: (UserDefaults) -> Void) {
        let domain = "app.quotabar.check.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        body(defaults)
    }

    private static func live() {
        precondition(geteuid() != 0, "Run under a standard user account")
        let ps = ProcessMonitor.readProcesses()
        var processMonitor = ProcessMonitor()
        let firstProcesses = processMonitor.sample()

        let system = SystemIOMonitor.diskCounters(path: "/")
        precondition(system?.devices.isEmpty == false && system?.bsdNames.isEmpty == false)
        let expansionPath = SystemIOMonitor.expansionPath
        let expansion = SystemIOMonitor.diskCounters(path: expansionPath)
        if FileManager.default.fileExists(atPath: expansionPath) {
            precondition(expansion?.devices.isEmpty == false && expansion?.bsdNames.isEmpty == false)
        }
        precondition(SystemIOMonitor.diskCounters(path: "/tmp") == nil)
        let interfaces = SystemIOMonitor.networkCounters()
        precondition(!interfaces.isEmpty && interfaces.keys.allSatisfy { $0.hasPrefix("en") })
        var monitor = SystemIOMonitor()
        let first = monitor.sample(paths: [])
        precondition(first.diskRates["/"] == IORates() && first.network == IORates())
        let gpuBefore = ProcessMonitor.gpuClients()
        Thread.sleep(forTimeInterval: 3)
        let second = monitor.sample(paths: [])
        precondition(second.diskRates["/"]?.receive != nil && second.diskRates["/"]?.send != nil)
        if expansion != nil {
            precondition(second.diskRates[expansionPath]?.receive != nil && second.diskRates[expansionPath]?.send != nil)
        }
        let gpuAfter = ProcessMonitor.gpuClients()
        let active = ProcessMonitor.activeGPU(previous: gpuBefore, current: gpuAfter, processes: [])
        print("LIVE_GPU_CLIENTS=\(gpuAfter.count) · advancing process names=\(active.count)")
        // A 32-bit kernel counter can wrap between samples. Nil correctly
        // represents that missed interval, so retry to verify a usable delta.
        var network = second.network
        for _ in 0..<3 where network.receive == nil || network.send == nil {
            Thread.sleep(forTimeInterval: 0.5)
            network = monitor.sample(paths: []).network
        }
        precondition(network.receive != nil && network.send != nil)
        print("LIVE_IO=PASS · / → \(system!.bsdNames.sorted()) · 2T → \(expansion?.bsdNames.sorted() ?? [])")
        print("LIVE_NETWORK=PASS · \(interfaces.keys.sorted().joined(separator: ", "))")
        let rankings = processMonitor.sample()
        precondition(firstProcesses.memory.count == 3 && rankings.cpu.count == 3 && rankings.memory.count == 3)
        let source = ps.isEmpty ? "libproc" : "ps"
        print("LIVE_PROCESSES=PASS · non-root \(source) returned CPU and RSS")
    }
}
