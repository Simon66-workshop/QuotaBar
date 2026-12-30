import AppKit
import Combine
import SwiftUI
import UserNotifications

@MainActor
final class UsageStore: ObservableObject {
    struct DiskLists {
        var visible: [DiskVolume] = []
        var hidden: [DiskVolume] = []

        var letters: [String: String] { DiskVolume.assignedLetters(in: visible + hidden) }
    }

    @Published var snap = Snapshot.vacant
    @Published var busy = false
    @Published var launchAtLogin: Bool
    @Published var notifyEnabled: Bool
    @Published var deviceUserCode: String = ""
    @Published var deviceNote: String = ""
    @Published var loginInProgress = false
    @Published var copiedNote: String = ""
    @Published private(set) var diskLists = DiskLists()
    @Published var memory: MemoryUsage?
    @Published private(set) var cpu = CpuUsage()
    @Published private(set) var gpu = GpuUsage()
    @Published private(set) var systemIO = SystemIOReading()
    @Published private(set) var processes = ProcessRankings()
    @Published private(set) var egress = EgressSample()
    @Published private(set) var egressBusy = false
    @Published private(set) var expectedIP = ""
    @Published private(set) var barItems = MenuBarItem.all
    @Published private(set) var showingSettings = false
    @Published var ignoredIDs: Set<String>
    @Published var expandedDiskID: String?
    @Published var diskHealth: [String: DiskHealth] = [:]
    @Published var healthBusyID: String?

    var disks: [DiskVolume] { diskLists.visible }
    var hiddenDisks: [DiskVolume] { diskLists.hidden }

    var onWillOpenBrowser: (() -> Void)?
    var onLoginFinished: (() -> Void)?
    /// Layout or measurement signal. The app coalesces these; identical keys do not resize.
    var onPanelRelayout: ((PanelRefitSignal) -> Void)?

    private var timer: AnyCancellable?
    private var diskTimer: AnyCancellable?
    private var sampleTimer: AnyCancellable?
    private var egressTimer: AnyCancellable?
    private var egressTask: Task<Void, Never>?
    private var lastEgressAlert: Date?
    private let egressLog = EgressStatusLog()
    private var cpuMonitor = CpuMonitor()
    private var ioMonitor = SystemIOMonitor()
    private var processMonitor = ProcessMonitor()
    private let sampleQueue = DispatchQueue(label: "app.quotabar.system", qos: .utility)
    private let diskQueue = DispatchQueue(label: "app.quotabar.volumes", qos: .utility)
    private let processQueue = DispatchQueue(label: "app.quotabar.processes", qos: .utility)
    private var sampleInFlight = false
    private var disksInFlight = false
    private var processesInFlight = false
    private var lastProcessTick: TimeInterval?
    private let defaultExpectedIP = EgressPreferences.defaultIP(hostnames: [ProcessInfo.processInfo.hostName])
    private var lastAlert: [LaneKey: Int] = [:]
    private var lastDiskAlert: [String: Int] = [:]
    private var authWatchers: [DispatchSourceFileSystemObject] = []
    private var watchFds: [Int32] = []
    private var deviceTask: Task<Void, Never>?
    private var watchDebounce: DispatchWorkItem?
    private var disksPrimed = false
    private var refreshRunning = false
    private var googleRefreshRunning = false
    private var liveIO = false
    private var lastCapacityTick = Date.distantPast
    private var forceDiskTick = false
    private var mountedAt: [String: Date] = [:]
    private var lastRefreshAt = Date.distantPast
    private var refreshQueued = false
    /// Service chosen in Connect. Included in the layout key so a picker change refits once.
    var connectPick: LaneKey = .grok

    init() {
        launchAtLogin = UserDefaults.standard.bool(forKey: "launchAtLogin")
        notifyEnabled = UserDefaults.standard.object(forKey: "notifyEnabled") as? Bool ?? true
        ignoredIDs = Set(UserDefaults.standard.stringArray(forKey: "qb.ignoredDisks") ?? [])
        expectedIP = EgressPreferences.expectedIP(in: .standard, defaultIP: defaultExpectedIP)
        lastEgressAlert = UserDefaults.standard.object(forKey: EgressPreferences.lastAlertKey) as? Date
        barItems = MenuBarItem.enabled(in: .standard)
        if notifyEnabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
        watchAuthDirs()
        DiskMonitor.start { [weak self] in
            self?.forceDiskTick = true
            self?.tickDisks()
        }
        tickDisks()
        tickSystem()
        tickProcesses()
        refreshEgress()
        Task {
            await refresh()
            if TokenReader.loadGrokAuth() == nil, TokenReader.grokAuthIsGhost(), !loginInProgress {
                startDeviceLogin()
            }
        }
        timer = Timer.publish(every: 90, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { await self?.refresh() }
            }
        rescheduleDiskTimer()
        sampleTimer = Timer.publish(every: 3, tolerance: 0.3, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.tickSystem()
                self?.tickProcesses()
            }
        egressTimer = Timer.publish(every: EgressMonitor.interval, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refreshEgress() }
    }

    #if QUOTABAR_COMPONENT_CHECK
    init(
        offline: Void, egress: EgressSample = EgressSample(), expectedIP: String = "",
        systemIO: SystemIOReading = SystemIOReading(), processes: ProcessRankings = ProcessRankings()
    ) {
        launchAtLogin = false
        notifyEnabled = false
        ignoredIDs = []
        self.egress = egress
        self.expectedIP = expectedIP
        self.systemIO = systemIO
        self.processes = processes
    }
    #endif

    func connectGrok(_ raw: String) async {
        TokenReader.clearDeadRefresh()
        guard TokenReader.savePasted(raw) else { return }
        await refresh()
    }

    func disconnectGrok() async {
        TokenReader.disconnectGrokSession()
        await refresh()
    }

    func openGrokLogin() {
        startDeviceLogin()
    }

    func startDeviceLogin() {
        deviceTask?.cancel()
        deviceUserCode = ""
        loginInProgress = true
        deviceNote = "Starting Grok device login…"
        deviceTask = Task { [weak self] in
            guard let self else { return }
            var openedBrowser = false
            defer {
                Task { @MainActor in
                    self.loginInProgress = false
                    if openedBrowser {
                        self.onLoginFinished?()
                    }
                }
            }
            do {
                let pending = try await GrokDeviceAuth.begin()
                await MainActor.run {
                    self.deviceUserCode = pending.userCode
                    self.deviceNote = "Authorize in the browser, then come back and click the bar."
                    self.onWillOpenBrowser?()
                }
                openedBrowser = true
                NSWorkspace.shared.open(pending.verifyURL)
                let auth = try await GrokDeviceAuth.poll(pending)
                if Task.isCancelled { return }
                TokenReader.clearDeadRefresh()
                let writeErr = TokenReader.persist(auth)
                await MainActor.run {
                    if let writeErr {
                        self.deviceNote = "CLI 没落盘；QuotaBar 也写失败：\(writeErr)"
                    } else {
                        self.deviceNote = "Signed in. Wrote key + expires_at to ~/.grok/auth.json"
                        self.deviceUserCode = ""
                    }
                }
                await refresh()
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await refresh()
            } catch {
                await MainActor.run {
                    self.deviceNote = "CLI 没落盘。QuotaBar device login failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func cancelDeviceLogin() {
        deviceTask?.cancel()
        deviceTask = nil
        loginInProgress = false
        deviceNote = "Login cancelled"
        deviceUserCode = ""
        onLoginFinished?()
    }

    func copyUserCode() {
        guard !deviceUserCode.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(deviceUserCode, forType: .string)
        flashCopied("User code copied")
    }

    func connectChatGPT(_ raw: String) async {
        guard TokenReader.saveCodexPasted(raw) else { return }
        await refresh()
    }

    func ignoreDisk(_ id: String) {
        ignoredIDs.insert(id)
        persistIgnored()
        applyDisks(disks + hiddenDisks)
        requestPanelRelayout()
    }

    func unignoreDisk(_ id: String) {
        ignoredIDs.remove(id)
        persistIgnored()
        applyDisks(disks + hiddenDisks)
        requestPanelRelayout()
    }

    private func persistIgnored() {
        UserDefaults.standard.set(Array(ignoredIDs), forKey: "qb.ignoredDisks")
    }

    func copySummary() {
        var lines: [String] = []
        for lane in snap.lanes where !lane.key.foldedIntoGrok {
            if lane.key == .google {
                lines.append(contentsOf: lane.googleSummaryLines)
                continue
            }
            if lane.key == .grok {
                lines.append("\(lane.key.title): \(lane.label) — \(LaneKey.sharedPoolCaption) — \(lane.sub)")
            } else {
                lines.append("\(lane.key.title): \(lane.label) — \(lane.sub)")
            }
        }
        lines.append("Memory: \(memory?.barLabel ?? "M —") · \(memory?.sizeLabel ?? "Unavailable")")
        lines.append(cpu.summary)
        if let averages = cpu.averageLine { lines.append(averages) }
        lines.append("\(gpu.summary) · \(gpu.engineLabel) · GPU memory (used / allocated) \(gpu.memoryLabel)")
        let letters = diskLists.letters
        for disk in disks.map(diskWithRates) {
            lines.append("\(letters[disk.id, default: "D"]) \(disk.name): \(Int(disk.usedPct.rounded()))% — \(disk.sizeLabel) · \(disk.statusLabel) · \(disk.rateLabel)")
        }
        let text = lines.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashCopied("Summary copied")
    }

    private func flashCopied(_ note: String) {
        copiedNote = note
        requestPanelRelayout()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.copiedNote == note else { return }
            self.copiedNote = ""
            self.requestPanelRelayout()
        }
    }

    /// Asks the open panel to measure again when layout-relevant content changed.
    /// An unchanged 90s refresh sends the same key and does no window work.
    /// Disk I/O ticks do not call this unless the row structure changed.
    func requestPanelRelayout() {
        onPanelRelayout?(.content(panelLayoutKey(parts: layoutParts())))
    }

    /// Natural band heights moved. The key is the measurement, not a request number.
    func requestMeasuredRefit(header: Double, usage: Double, bottom: Double) {
        let key = panelMeasureKey(
            header: header,
            usage: usage,
            bottom: bottom,
            epsilon: PanelFitMetrics.heightEpsilon
        )
        onPanelRelayout?(.measure(key))
    }

    func noteConnectPick(_ key: LaneKey) {
        guard connectPick != key else { return }
        connectPick = key
        requestPanelRelayout()
    }

    /// Rows and chrome that can change the panel's height. Percents, rates, and
    /// the "live · Ns ago" clock are omitted so a quiet refresh does not refit.
    private func layoutParts() -> [String] {
        var parts: [String] = []
        for lane in snap.lanes where !lane.key.foldedIntoGrok {
            parts.append(laneLayoutToken(lane))
        }
        parts.append("copied:\(copiedNote)")
        parts.append("pick:\(connectPick.rawValue)")
        parts.append("login:\(loginInProgress ? 1 : 0)")
        parts.append("code:\(deviceUserCode)")
        parts.append("note:\(deviceNote)")
        parts.append("cpu:\(cpu.topology.groups.map { $0.indices.count })")
        parts.append("settings:\(showingSettings)")
        parts.append("processes:\(processes.cpu.count):\(processes.memory.count):\(!processes.activeGPU.isEmpty)")
        parts.append("expansionIO:\(systemIO.diskRates[SystemIOMonitor.expansionPath] != nil)")
        parts.append("disks:\(diskLayoutToken(disks))")
        parts.append("hidden:\(diskLayoutToken(hiddenDisks))")
        parts.append("expanded:\(expandedDiskID ?? "")")
        parts.append("healthBusy:\(healthBusyID ?? "")")
        if let id = expandedDiskID, let health = diskHealth[id] {
            parts.append("health:\(health.line)")
        } else {
            parts.append("health:")
        }
        return parts
    }

    private func laneLayoutToken(_ lane: Lane) -> String {
        let placement: String
        switch lane.tone {
        case .empty: placement = "connect"
        case .error: placement = "error"
        default: placement = "listed"
        }
        let details = lane.details.map(\.label).joined(separator: "/")
        let google = lane.googleGroups.map { group in
            "\(group.name)|\(group.description)|" + group.buckets.map {
                "\($0.id)|\($0.name)|\($0.window)|\($0.resetLabel())"
            }.joined(separator: "/")
        }.joined(separator: "/")
        let note = lane.googleStaleNote ?? lane.sub
        return "\(lane.key.rawValue)|\(placement)|\(note)|\(lane.window)|\(details)|\(google)"
    }

    func toggleInspect(_ disk: DiskVolume) {
        if expandedDiskID == disk.id {
            expandedDiskID = nil
            requestPanelRelayout()
            return
        }
        expandedDiskID = disk.id
        if diskHealth[disk.id] != nil {
            requestPanelRelayout()
            return
        }
        healthBusyID = disk.id
        requestPanelRelayout()
        let id = disk.id
        let path = disk.path
        Task.detached {
            let health = DiskMonitor.health(uuid: id, path: path)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.diskHealth[id] = health
                if self.healthBusyID == id { self.healthBusyID = nil }
                self.requestPanelRelayout()
            }
        }
    }

    var egressHealth: EgressHealth { egress.health(expectedIP: expectedIP) }

    var egressTokens: [Snapshot.BarToken] {
        let tone: Tone
        switch egressHealth {
        case .pending: tone = .empty
        case .healthy: tone = .ok
        case .transient: tone = .warn
        case .proxyUnavailable, .unexpectedIP, .restrictedCountry: tone = .crit
        }
        return [Snapshot.BarToken(text: "●", tone: tone), Snapshot.BarToken(text: egress.location?.country ?? "IP", tone: .ok)]
    }

    var forwarderTokens: [Snapshot.BarToken] {
        let tone: Tone
        switch egress.proxy {
        case .reachable: tone = .ok
        case .unreachable: tone = .crit
        case .unknown: tone = egress.checkedAt == nil ? .empty : .warn
        }
        return [Snapshot.BarToken(text: "●", tone: tone), Snapshot.BarToken(text: "FW", tone: .ok)]
    }

    var forwarderLabel: String {
        switch egress.proxy {
        case .reachable: "可连接"
        case .unreachable: "无法连接"
        case .unknown: "—"
        }
    }

    func setBarItem(_ item: MenuBarItem, enabled: Bool) {
        item.setEnabled(enabled, in: .standard)
        if enabled { barItems.insert(item) } else { barItems.remove(item) }
    }

    func setExpectedIP(_ ip: String?) {
        if let ip {
            UserDefaults.standard.set(ip.trimmingCharacters(in: .whitespacesAndNewlines), forKey: EgressPreferences.expectedIPKey)
        } else {
            UserDefaults.standard.removeObject(forKey: EgressPreferences.expectedIPKey)
        }
        expectedIP = EgressPreferences.expectedIP(in: .standard, defaultIP: defaultExpectedIP)
        egressLog.record(egress, expectedIP: expectedIP)
        notifyEgressIfNeeded()
    }

    func refreshEgress() {
        guard egressTask == nil else { return }
        egressBusy = true
        egressTask = Task { [weak self] in
            let sample = await EgressMonitor.sample()
            guard let self, !Task.isCancelled else { return }
            self.egress = sample
            self.egressLog.record(sample, expectedIP: self.expectedIP)
            self.egressBusy = false
            self.egressTask = nil
            self.notifyEgressIfNeeded()
        }
    }

    func showEgressLog() async {
        guard let target = await egressLog.finderTarget() else { return }
        switch target {
        case .file(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .directory(let url):
            _ = try? await NSWorkspace.shared.open(url, configuration: .init())
        }
    }

    private func notifyEgressIfNeeded() {
        let now = Date()
        let health = egressHealth
        guard notifyEnabled, health.shouldNotify(at: now, lastAlert: lastEgressAlert) else { return }
        lastEgressAlert = now
        UserDefaults.standard.set(now, forKey: EgressPreferences.lastAlertKey)
        let message = UNMutableNotificationContent()
        message.title = "QuotaBar · 出口 IP 异常"
        message.body = [health.label, egress.location?.ip, egress.location?.label]
            .compactMap { $0 }.joined(separator: " · ")
        message.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "quotabar.egress", content: message, trigger: nil)
        )
    }

    func diskWithRates(_ disk: DiskVolume) -> DiskVolume {
        var disk = disk
        let rate = systemIO.diskRates[disk.path]
        disk.readBps = rate?.receive
        disk.writeBps = rate?.send
        return disk
    }

    func showSettings(_ show: Bool) {
        guard showingSettings != show else { return }
        showingSettings = show
        requestPanelRelayout()
    }

    func setLiveIO(_ on: Bool) {
        liveIO = on
        if !on { showSettings(false) }
        rescheduleDiskTimer()
        if on {
            tickProcesses(force: true)
            forceDiskTick = true
            tickDisks()
        }
    }

    private func rescheduleDiskTimer() {
        diskTimer?.cancel()
        let every: TimeInterval = liveIO ? 3 : 12
        diskTimer = Timer.publish(every: every, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                self?.tickDisks()
            }
    }

    func refresh() async {
        if refreshRunning {
            refreshQueued = true
            return
        }
        refreshRunning = true
        busy = true
        lastRefreshAt = Date()
        defer {
            busy = false
            refreshRunning = false
            lastRefreshAt = Date()
        }
        await refreshUsage(
            loadGoogle: { await UsageSources.source(for: .google)?.load() ?? UsageSources.emptyLane(.google) },
            loadNonGoogle: UsageSources.loadNonGoogle
        )
        requestPanelRelayout()
        if liveIO { forceDiskTick = true }
        tickDisks()
        notifyIfNeeded(snap)
        if refreshQueued {
            refreshQueued = false
            Task { await self.refresh() }
        }
    }

    func refreshUsage(loadGoogle: @escaping () async -> Lane, loadNonGoogle: () async -> [Lane]) async {
        startGoogleRefresh(loadGoogle: loadGoogle)
        let loaded = await loadNonGoogle()
        snap = Snapshot.assemble(loaded + [snap[.google]], fetchedAt: Date())
    }

    private func startGoogleRefresh(loadGoogle: @escaping () async -> Lane) {
        guard !googleRefreshRunning else { return }
        googleRefreshRunning = true
        Task { [weak self] in
            let lane = await loadGoogle()
            guard let self else { return }
            // Keep the slot through publication so another GO query cannot overtake this result.
            defer { self.googleRefreshRunning = false }
            self.snap.updateGoogle(lane)
            self.requestPanelRelayout()
            self.notifyIfNeeded(self.snap)
        }
    }

    func toggleNotify() {
        notifyEnabled.toggle()
        UserDefaults.standard.set(notifyEnabled, forKey: "notifyEnabled")
        if notifyEnabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    func toggleLaunchAtLogin() {
        launchAtLogin.toggle()
        UserDefaults.standard.set(launchAtLogin, forKey: "launchAtLogin")
        do {
            if launchAtLogin {
                try LaunchAgent.install()
            } else {
                try LaunchAgent.remove()
            }
        } catch {
            launchAtLogin.toggle()
            UserDefaults.standard.set(launchAtLogin, forKey: "launchAtLogin")
        }
    }

    func quit() {
        stopWatch()
        timer?.cancel()
        diskTimer?.cancel()
        sampleTimer?.cancel()
        egressTimer?.cancel()
        egressTask?.cancel()
        DiskMonitor.stop()
        deviceTask?.cancel()
        NSApplication.shared.terminate(nil)
    }

    private func watchAuthDirs() {
        let dirs = [
            TokenReader.grokDir().path,
            TokenReader.home().appendingPathComponent(".codex").path,
        ]
        for dir in dirs {
            let isOptional = dir.hasSuffix(".codex")
            if isOptional {
                if !FileManager.default.fileExists(atPath: dir) { continue }
            } else {
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            watchFds.append(fd)
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .delete],
                queue: .main
            )
            src.setEventHandler { [weak self] in
                guard let self else { return }
                self.watchDebounce?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.refreshRunning else { return }
                    if Date().timeIntervalSince(self.lastRefreshAt) < 8 { return }
                    Task { await self.refresh() }
                }
                self.watchDebounce = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
            }
            src.setCancelHandler { [fd] in
                close(fd)
            }
            authWatchers.append(src)
            src.resume()
        }
    }

    private func stopWatch() {
        watchDebounce?.cancel()
        for src in authWatchers { src.cancel() }
        authWatchers.removeAll()
        watchFds.removeAll()
    }

    private func notifyIfNeeded(_ snap: Snapshot) {
        guard notifyEnabled else { return }
        for lane in snap.lanes where !lane.key.foldedIntoGrok && !lane.isGoogleStale {
            // Preserve one GO alert at the highest actual window's threshold;
            // this is alert routing only, not a combined display value.
            let googleAlertBucket = lane.googleMenuGroup.map { group in
                GoogleQuotaPeriod.allCases.compactMap { group.bucket(for: $0) }
            }?.max { $0.shownUsedPct < $1.shownUsedPct }
            guard let used = googleAlertBucket.map({ Double($0.shownUsedPct) }) ?? lane.usedPct else {
                lastAlert[lane.key] = nil
                continue
            }
            if used < 80 { lastAlert[lane.key] = nil }
            guard used >= 85 else { continue }
            let bucket = used >= 95 ? 95 : 85
            if lastAlert[lane.key] == bucket { continue }
            lastAlert[lane.key] = bucket
            let content = UNMutableNotificationContent()
            content.title = "\(lane.key.title) usage is high"
            if let googleAlertBucket {
                content.body = "\(Int(used))% used · Gemini Models · \(googleAlertBucket.windowLabel) · \(googleAlertBucket.resetLabel())"
            } else {
                content.body = "\(Int(used))% used this period. \(lane.sub)"
            }
            content.sound = .default
            let req = UNNotificationRequest(
                identifier: "quotabar.\(lane.key.rawValue).\(bucket)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(req)
        }
        for disk in disks {
            if disk.usedPct < 85 { lastDiskAlert[disk.id] = nil }
            guard disk.usedPct >= 90 else { continue }
            let bucket = disk.usedPct >= 96 ? 96 : 90
            if lastDiskAlert[disk.id] == bucket { continue }
            lastDiskAlert[disk.id] = bucket
            let content = UNMutableNotificationContent()
            content.title = "\(disk.name) is \(Int(disk.usedPct.rounded()))% full"
            content.body = "\(disk.sizeLabel) · \(disk.kindLabel)"
            content.sound = .default
            let req = UNNotificationRequest(
                identifier: "quotabar.disk.\(disk.id).\(bucket)",
                content: content,
                trigger: nil
            )
            UNUserNotificationCenter.current().add(req)
        }
    }

    private func tickSystem() {
        guard !sampleInFlight else { return }
        sampleInFlight = true
        let previousCPU = cpuMonitor
        let previousGPU = gpu
        let previousIO = ioMonitor
        let paths = (disks + hiddenDisks).map(\.path)
        sampleQueue.async { [weak self] in
            var monitor = previousCPU
            let nextCPU = monitor.sample()
            let nextGPU = GpuMonitor.snapshot(previous: previousGPU)
            let nextMemory = MemoryMonitor.snapshot()
            var ioMonitor = previousIO
            let nextIO = ioMonitor.sample(paths: paths)
            let updatedIO = ioMonitor
            let updatedMonitor = monitor
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.sampleInFlight = false
                self.cpuMonitor = updatedMonitor
                self.ioMonitor = updatedIO
                let topologyChanged = self.cpu.topology != nextCPU.topology
                if self.cpu != nextCPU { self.cpu = nextCPU }
                if self.gpu != nextGPU { self.gpu = nextGPU }
                if self.memory != nextMemory { self.memory = nextMemory }
                let path = SystemIOMonitor.expansionPath
                let expansionChanged = (self.systemIO.diskRates[path] == nil) != (nextIO.diskRates[path] == nil)
                if self.systemIO != nextIO { self.systemIO = nextIO }
                if topologyChanged || expansionChanged { self.requestPanelRelayout() }
            }
        }
    }

    private func tickProcesses(force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !processesInFlight else { return }
        if !force, !liveIO, let lastProcessTick, now - lastProcessTick < 11.5 { return }
        lastProcessTick = now
        processesInFlight = true
        let previousMonitor = processMonitor
        processQueue.async { [weak self] in
            var monitor = previousMonitor
            let sample = monitor.sample()
            let updated = monitor
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.processMonitor = updated
                self.processesInFlight = false
                if self.processes != sample {
                    let old = self.processes
                    let rowsChanged = old.cpu.count != sample.cpu.count || old.memory.count != sample.memory.count
                        || old.activeGPU.isEmpty != sample.activeGPU.isEmpty
                    self.processes = sample
                    if rowsChanged { self.requestPanelRelayout() }
                }
            }
        }
    }

    private func tickDisks() {
        guard !disksInFlight else { return }
        if !forceDiskTick, !liveIO, Date().timeIntervalSince(lastCapacityTick) < 12 { return }
        forceDiskTick = false
        lastCapacityTick = Date()
        disksInFlight = true
        diskQueue.async { [weak self] in
            let snapshot = DiskMonitor.snapshot()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.disksInFlight = false
                self.applyDisks(snapshot)
                if self.forceDiskTick { self.tickDisks() }
            }
        }
    }

    private func applyDisks(_ snapshot: [DiskVolume]) {
        let previous = disks
        let previousAll = disks + hiddenDisks
        var next = snapshot

        let now = Date()
        if disksPrimed {
            let oldIds = Set(previousAll.map(\.id))
            let newIds = Set(next.map(\.id))
            let added = next.filter {
                !oldIds.contains($0.id) && !ignoredIDs.contains($0.id) && !$0.suggestedIgnore
            }
            let removed = previousAll.filter {
                !newIds.contains($0.id) && !ignoredIDs.contains($0.id) && !$0.suggestedIgnore
            }
            if !added.isEmpty || !removed.isEmpty {
                announceDisks(added: added, removed: removed)
            }
            for disk in added { mountedAt[disk.id] = now }
            for disk in removed { mountedAt[disk.id] = nil }
        }
        disksPrimed = true
        mountedAt = mountedAt.filter { key, _ in next.contains(where: { $0.id == key }) }
        next = next.map { disk in
            var copy = disk
            if let at = mountedAt[disk.id], now.timeIntervalSince(at) < 8 {
                copy.justChanged = "just mounted"
            }
            return copy
        }
        lastDiskAlert = lastDiskAlert.filter { key, _ in next.contains(where: { $0.id == key }) }
        diskHealth = diskHealth.filter { key, _ in next.contains(where: { $0.id == key }) }
        if let expandedDiskID, !next.contains(where: { $0.id == expandedDiskID }) {
            self.expandedDiskID = nil
        }

        next.sort { a, b in
            let aExt = a.kind == .external
            let bExt = b.kind == .external
            if aExt != bExt { return !aExt }
            if aExt { return DiskVolume.externalOrder(a, b) }
            let aNew = a.justChanged != nil
            let bNew = b.justChanged != nil
            if aNew != bNew { return aNew }
            if abs(a.usedPct - b.usedPct) >= 0.5 { return a.usedPct > b.usedPct }
            if a.isRoot != b.isRoot { return a.isRoot }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        let visible = next.filter { !ignoredIDs.contains($0.id) }
        let hidden = next.filter { ignoredIDs.contains($0.id) }

        let beforeLayout = diskLayoutToken(previous) + "#" + diskLayoutToken(hiddenDisks)
        let afterLayout = diskLayoutToken(visible) + "#" + diskLayoutToken(hidden)
        if afterLayout == beforeLayout, sameDisks(previous, visible) { return }
        diskLists = DiskLists(visible: visible, hidden: hidden)
        notifyIfNeeded(snap)
        if afterLayout != beforeLayout {
            requestPanelRelayout()
        }
    }

    /// Names, capacities, mount badges, and hidden rows change the panel. Rates and percents do not.
    private func diskLayoutToken(_ list: [DiskVolume]) -> String {
        list.map { "\($0.id)\u{1f}\($0.name)\u{1f}\($0.kindLabel)\u{1f}\($0.totalBytes)\u{1f}\($0.justChanged ?? "")\u{1f}\($0.ignoreHint ?? "")" }
            .joined(separator: "\u{1e}")
    }

    private func sameDisks(_ a: [DiskVolume], _ b: [DiskVolume]) -> Bool {
        guard a.count == b.count else { return false }
        for (x, y) in zip(a, b) {
            if x.id != y.id { return false }
            if x.kind != y.kind { return false }
            if Int(x.usedPct.rounded()) != Int(y.usedPct.rounded()) { return false }
            if x.statusLabel != y.statusLabel { return false }
            if x.justChanged != y.justChanged { return false }
        }
        return true
    }

    private func announceDisks(added: [DiskVolume], removed: [DiskVolume]) {
        let bits = added.map { "\($0.name) mounted · \($0.sizeLabel)" }
            + removed.map { "\($0.name) ejected" }
        if !bits.isEmpty { flashCopied(bits.joined(separator: "  ·  ")) }
        guard notifyEnabled else { return }
        for disk in added {
            let content = UNMutableNotificationContent()
            content.title = "\(disk.name) mounted"
            content.body = "\(disk.kindLabel) · \(disk.sizeLabel)"
            content.sound = .default
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "quotabar.disk.add.\(disk.id).\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil)
            )
        }
        for disk in removed {
            let content = UNMutableNotificationContent()
            content.title = "\(disk.name) ejected"
            content.body = disk.kindLabel
            UNUserNotificationCenter.current().add(
                UNNotificationRequest(identifier: "quotabar.disk.remove.\(disk.id).\(Int(Date().timeIntervalSince1970))", content: content, trigger: nil)
            )
        }
    }
}

enum LaunchAgent {
    static var label: String { "app.quotabar.mac" }
    static var plistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    static func programPath() -> String {
        if let exec = Bundle.main.executablePath, !exec.isEmpty { return exec }
        return CommandLine.arguments[0]
    }

    static func install() throws {
        let program = programPath()
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(program)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <false/>
        </dict>
        </plist>
        """
        try FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try body.write(to: plistURL, atomically: true, encoding: .utf8)
        _ = try? shell("/bin/launchctl", "unload", plistURL.path)
        _ = try? shell("/bin/launchctl", "load", plistURL.path)
    }

    static func remove() throws {
        _ = try? shell("/bin/launchctl", "unload", plistURL.path)
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    @discardableResult
    private static func shell(_ args: String...) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: args[0])
        task.arguments = Array(args.dropFirst())
        try task.run()
        task.waitUntilExit()
        return task.terminationStatus
    }
}
