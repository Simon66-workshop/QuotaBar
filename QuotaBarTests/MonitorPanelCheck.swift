import AppKit
import SwiftUI

@main
struct MonitorPanelCheck {
    @MainActor
    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let store = makeStore()
        for settings in [false, true] {
            try check(store: store, settings: settings)
        }
    }

    @MainActor
    private static func makeStore() -> UsageStore {
        let location = EgressLocation.trace(Data("ip=1234:5678:9abc:def0:1234:5678:9abc:def0\nloc=US\ncolo=IAD".utf8))
        let store = UsageStore(
            offline: (), egress: EgressSample(location: location, proxy: .reachable, checkedAt: Date()),
            expectedIP: "1234:5678:9abc:def0:1234:5678:9abc:def0",
            systemIO: SystemIOReading(
                diskRates: ["/": IORates(receive: 987_654_321, send: 987_654_321),
                            SystemIOMonitor.expansionPath: IORates(receive: 9_876_543_210, send: nil)],
                network: IORates(receive: 1_500, send: 3_108_000)
            ),
            processes: ProcessRankings(
                readings: (1...4).map {
                    .init(id: Int32($0), name: "A very long process name with spaces \($0)",
                          cpuPercent: 324.5, residentKiB: 4_404_019)
                },
                activeGPU: ["A GPU client with a very long process name to shorten", "Another active client"]
            )
        )
        store.snap = .assemble([.used(.grok, percent: 21, sub: "shared pool"),
                                .used(.gpt, percent: 15, sub: "5h + weekly"),
                                .used(.google, percent: 42, sub: "official quotas")])
        return store
    }

    @MainActor
    private static func check(store: UsageStore, settings: Bool) throws {
        let fit = PanelFitModel()
        store.showSettings(settings)
        let content = MenuPanel(probeEpoch: fit.epoch, grokSessionPresent: true)
            .environmentObject(store)
            .environmentObject(fit)
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.colorScheme, .dark)
        let width = PanelFitMetrics.panelWidth
        let host = NSHostingController(rootView: content)
        host.view.appearance = NSAppearance(named: .darkAqua)
        host.view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
        let window = NSWindow(contentRect: host.view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host.view
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        let full = host.sizeThatFits(in: NSSize(width: width, height: .greatestFiniteMagnitude))
        precondition(abs(full.width - width) < 1 && full.height > 150 && full.height < 900)
        host.view.setFrameSize(full)
        host.view.layoutSubtreeIfNeeded()
        try save(host.view, name: settings ? "settings" : "monitors")

        let cap = 190.0
        let plan = fitPanel(measured: full.height, header: fit.header, usage: fit.usage, bottom: fit.bottom,
                            verticalPadding: PanelFitMetrics.verticalPadding, sectionSpacing: PanelFitMetrics.sectionSpacing,
                            cap: cap, epsilon: PanelFitMetrics.heightEpsilon,
                            currentlyScrolling: false, hysteresis: PanelFitMetrics.scrollHysteresis)
        precondition(plan.height == cap && plan.scroll != .none)
        fit.apply(plan)
        host.view.setFrameSize(NSSize(width: width, height: plan.height))
        window.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        host.view.layoutSubtreeIfNeeded()
        guard let scroll = scrollView(in: host.view), let document = scroll.documentView else {
            preconditionFailure("The capped panel must expose a native scroll view")
        }
        let bottom = document.bounds.maxY - scroll.contentView.bounds.height
        precondition(bottom > 0)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: bottom))
        scroll.reflectScrolledClipView(scroll.contentView)
        precondition(scroll.contentView.bounds.origin.y > 0)
        print("PANEL_\(settings ? "SETTINGS" : "MONITORS")=PASS · intrinsic \(Int(full.width))×\(Int(full.height)) · scrollable at \(Int(cap)) pt")
    }

    private static func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { scrollView(in: $0) }.first
    }

    private static func save(_ view: NSView, name: String) throws {
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            preconditionFailure("Missing panel bitmap")
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let path = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try bitmap.representation(using: .png, properties: [:])!.write(to: path.appendingPathComponent("\(name).png"))
    }
}
