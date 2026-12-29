import AppKit
import Darwin
import DiskArbitration
import Foundation
import IOKit

/// Mount list comes from FileManager / NSWorkspace.
/// Mount notifications run on the main queue. Capacity snapshots and health
/// checks run off-main and only use local state.
final class DiskMonitor {
    static let shared = DiskMonitor()

    static func start(onChange: @escaping () -> Void) {
        shared.start(onChange: onChange)
    }

    static func stop() {
        shared.stop()
    }

    static func snapshot() -> [DiskVolume] {
        shared.snapshot()
    }

    static func health(uuid: String, path: String) -> DiskHealth {
        shared.health(uuid: uuid, path: path)
    }

    private var observers: [NSObjectProtocol] = []
    private var onChange: (() -> Void)?

    private var notifyPort: IONotificationPortRef?
    private var addedIter: io_iterator_t = 0
    private var removedIter: io_iterator_t = 0

    private var rebuildWork: DispatchWorkItem?
    private var daSession: DASession?
    private var daReady = false

    private init() {}

    func start(onChange: @escaping () -> Void) {
        stop()
        self.onChange = onChange
        armIOKitNotifications()
        armDiskArbitration()

        let nc = NSWorkspace.shared.notificationCenter
        let names: [NSNotification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
            NSWorkspace.didWakeNotification,
        ]
        for name in names {
            let token = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleRebuild()
            }
            observers.append(token)
        }
    }

    func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        for token in observers { nc.removeObserver(token) }
        observers.removeAll()
        rebuildWork?.cancel()
        rebuildWork = nil
        disarmIOKitNotifications()
        onChange = nil
        if let session = daSession {
            DASessionSetDispatchQueue(session, nil)
        }
        daSession = nil
        daReady = false
    }

    func noteHotPlug() {
        guard daReady else { return }
        scheduleRebuild()
    }

    func topologyDidChange() {
        scheduleRebuild()
    }

    private func scheduleRebuild() {
        rebuildWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.onChange?()
        }
        rebuildWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }

    func snapshot() -> [DiskVolume] {
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeLocalizedNameKey,
            .volumeTotalCapacityKey,
            .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeIsInternalKey,
            .volumeIsEjectableKey,
            .volumeIsRemovableKey,
            .volumeIsLocalKey,
            .volumeIsReadOnlyKey,
            .volumeIsRootFileSystemKey,
            .volumeUUIDStringKey,
        ]
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        let session = DASessionCreate(kCFAllocatorDefault)
        var seen = Set<String>()
        var out: [DiskVolume] = []

        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.volumeIsLocal == false { continue }
            let name = (values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !shouldSkip(name: name, path: url.path) else { continue }
            if isDiskImage(url) { continue }

            let total = Int64(values.volumeTotalCapacity ?? 0)
            guard total >= 1_000_000_000 else { continue }

            let freeAvail = Int64(values.volumeAvailableCapacity ?? 0)
            let free = freeAvail > 0 ? freeAvail : Int64(values.volumeAvailableCapacityForImportantUsage ?? 0)
            let usedPct = total > 0 ? min(100, max(0, Double(total - max(0, free)) / Double(total) * 100)) : 0

            let uuid = values.volumeUUIDString ?? url.path
            if seen.contains(uuid) { continue }
            seen.insert(uuid)

            let kind = classify(url: url, values: values, session: session)
            let hint = ignoreHint(name: name, url: url)

            out.append(DiskVolume(
                id: uuid,
                name: name,
                path: url.path,
                kind: kind,
                totalBytes: total,
                freeBytes: max(0, free),
                usedPct: usedPct,
                isReadOnly: values.volumeIsReadOnly == true,
                isRoot: values.volumeIsRootFileSystem == true,
                justChanged: nil,
                suggestedIgnore: hint != nil,
                ignoreHint: hint
            ))
        }

        return out
    }

    private func shouldSkip(name: String, path: String) -> Bool {
        let banned = [
            "Preboot", "Recovery", "VM", "Update", "iSCPreboot", "xarts",
            "Hardware", "Cryptexes", "iOS", "watchOS", "tvOS",
        ]
        if banned.contains(name) { return true }
        let lower = path.lowercased()
        if lower.contains("com.apple.timemachine") { return true }
        if lower.contains("mobilebackups") { return true }
        if lower.contains("/system/volumes/preboot") { return true }
        if lower.contains("/system/volumes/vm") { return true }
        if lower.contains("/system/volumes/update") { return true }
        if name.hasPrefix(".") { return true }
        return false
    }

    private func ignoreHint(name: String, url: URL) -> String? {
        let n = name.lowercased()
        let p = url.path.lowercased()
        var hint: String?
        if n.contains("time machine") || n.contains("timemachine") { hint = "Time Machine" }
        else if vmHints.contains(where: { n.contains($0) || p.contains($0) }) { hint = "virtual machine" }
        else if p.contains("/library/containers/") { hint = "virtual machine" }
        else {
            // Path probes only when the name didn't already tell us.
            let backup = url.appendingPathComponent("Backups.backupdb")
            let tm = url.appendingPathComponent(".com.apple.timemachine")
            if FileManager.default.fileExists(atPath: backup.path)
                || FileManager.default.fileExists(atPath: tm.path)
            {
                hint = "Time Machine"
            }
        }
        return hint
    }

    private var vmHints: [String] {
        ["parallels", "vmware", "virtualbox", "utm disk", "docker", "colima", "rancher", "lima"]
    }

    private func isDiskImage(_ url: URL) -> Bool {
        let path = url.path.lowercased()
        if path.contains(".dmg") || path.contains("/diskimages/") { return true }
        var s = statfs()
        guard statfs(url.path, &s) == 0 else { return false }
        let from = mntfrom(&s)
        return from.contains("diskimage") || from.hasPrefix("/dev/diskimage")
    }

    private func mntfrom(_ s: inout statfs) -> String {
        withUnsafePointer(to: &s.f_mntfromname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                String(cString: $0)
            }
        }
    }

    /// Volume appear / disappear / path change. Whole-disk noise is ignored.
    private func armDiskArbitration() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
        daSession = session
        DASessionSetDispatchQueue(session, DispatchQueue.main)
        DARegisterDiskAppearedCallback(session, nil, { disk, _ in
            guard DiskMonitor.hasVolume(disk) else { return }
            DiskMonitor.shared.noteHotPlug()
        }, nil)
        DARegisterDiskDisappearedCallback(session, nil, { disk, _ in
            guard DiskMonitor.hasVolume(disk) || DiskMonitor.isWholeDisk(disk) else { return }
            DiskMonitor.shared.noteHotPlug()
        }, nil)
        let watch = [kDADiskDescriptionVolumePathKey] as CFArray
        DARegisterDiskDescriptionChangedCallback(session, nil, watch, { disk, _, _ in
            guard DiskMonitor.hasVolume(disk) else { return }
            DiskMonitor.shared.noteHotPlug()
        }, nil)
        // Existing disks are delivered as appeared on register — skip that flood.
        DispatchQueue.main.async { [weak self] in
            self?.daReady = true
        }
    }

    private static func description(_ disk: DADisk?) -> NSDictionary? {
        guard let disk, let raw = DADiskCopyDescription(disk) else { return nil }
        return raw as NSDictionary
    }

    private static func hasVolume(_ disk: DADisk?) -> Bool {
        description(disk)?[kDADiskDescriptionVolumePathKey] != nil
    }

    private static func isWholeDisk(_ disk: DADisk?) -> Bool {
        description(disk)?[kDADiskDescriptionMediaWholeKey] as? Bool == true
    }

    /// Fixed + External PCI-E / USB SSDs are external. Do not require ejectable.
    private func classify(url: URL, values: URLResourceValues, session: DASession?) -> DiskKind {
        if let session, let kind = daKind(url, session: session) { return kind }
        if values.volumeIsInternal == false { return .external }
        if values.volumeIsEjectable == true || values.volumeIsRemovable == true { return .external }
        return .internalDrive
    }

    private func daKind(_ url: URL, session: DASession) -> DiskKind? {
        let cfURL = url as CFURL
        guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, cfURL),
              let raw = DADiskCopyDescription(disk)
        else { return nil }
        let desc = raw as NSDictionary
        if desc[kDADiskDescriptionVolumeNetworkKey] as? Bool == true { return nil }

        let proto = ((desc[kDADiskDescriptionDeviceProtocolKey] as? String) ?? "").lowercased()
        if proto.contains("usb")
            || proto.contains("thunderbolt")
            || proto.contains("firewire")
            || proto.contains("secure digital")
        {
            return .external
        }

        if let deviceInternal = desc[kDADiskDescriptionDeviceInternalKey] as? Bool {
            return deviceInternal ? .internalDrive : .external
        }
        return nil
    }

    private func armIOKitNotifications() {
        disarmIOKitNotifications()
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        notifyPort = port
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)

        let callback: IOServiceMatchingCallback = { _, iterator in
            var service = IOIteratorNext(iterator)
            while service != 0 {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }
            DispatchQueue.main.async {
                DiskMonitor.shared.topologyDidChange()
            }
        }

        if let matching = IOServiceMatching("IOBlockStorageDriver") {
            if IOServiceAddMatchingNotification(
                port,
                kIOFirstMatchNotification,
                matching,
                callback,
                nil,
                &addedIter
            ) == KERN_SUCCESS {
                drain(addedIter)
            }
        }
        if let matching = IOServiceMatching("IOBlockStorageDriver") {
            if IOServiceAddMatchingNotification(
                port,
                kIOTerminatedNotification,
                matching,
                callback,
                nil,
                &removedIter
            ) == KERN_SUCCESS {
                drain(removedIter)
            }
        }
    }

    private func disarmIOKitNotifications() {
        if let port = notifyPort {
            IONotificationPortSetDispatchQueue(port, nil)
        }
        if addedIter != 0 {
            IOObjectRelease(addedIter)
            addedIter = 0
        }
        if removedIter != 0 {
            IOObjectRelease(removedIter)
            removedIter = 0
        }
        if let port = notifyPort {
            IONotificationPortDestroy(port)
            notifyPort = nil
        }
    }

    private func drain(_ iterator: io_iterator_t) {
        var service = IOIteratorNext(iterator)
        while service != 0 {
            IOObjectRelease(service)
            service = IOIteratorNext(iterator)
        }
    }

    /// One-shot SMART / bus / temperature. Never call from the 3s I/O timer.
    func health(uuid: String, path: String) -> DiskHealth {
        var smart = "SMART unavailable"
        var bus = ""
        var notes: [String] = []

        if let session = DASessionCreate(kCFAllocatorDefault) {
            let url = URL(fileURLWithPath: path, isDirectory: true) as CFURL
            if let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url),
               let raw = DADiskCopyDescription(disk)
            {
                let desc = raw as NSDictionary
                if let proto = desc["DADeviceProtocol"] as? String, !proto.isEmpty {
                    bus = proto
                }
                if let model = desc["DADeviceModel"] as? String, !model.isEmpty {
                    notes.append(model.trimmingCharacters(in: .whitespaces))
                }
                if desc["DADeviceInternal"] as? Bool == true { notes.append("internal") }
                if desc["DAMediaEjectable"] as? Bool == true { notes.append("ejectable") }
            }
        }

        if let info = diskutilInfo(path) {
            if let status = info["SMARTStatus"] as? String, !status.isEmpty {
                switch status.lowercased() {
                case "verified": smart = "SMART verified"
                case "failing", "failing now": smart = "SMART failing"
                case "not supported": smart = "SMART not supported"
                default: smart = "SMART \(status)"
                }
            }
            if let proto = info["BusProtocol"] as? String, !proto.isEmpty { bus = proto }
            if let solid = info["SolidState"] as? Bool {
                notes.append(solid ? "SSD" : "HDD")
            }
        }

        var seen = Set<String>()
        notes = notes.filter { seen.insert($0.lowercased()).inserted }
        return DiskHealth(
            smart: smart,
            bus: bus,
            temperature: nil,
            note: notes.joined(separator: " · ")
        )
    }

    private func diskutilInfo(_ path: String) -> [String: Any]? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        task.arguments = ["info", "-plist", path]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, !data.isEmpty else { return nil }
            var fmt = PropertyListSerialization.PropertyListFormat.xml
            return try PropertyListSerialization.propertyList(from: data, options: [], format: &fmt) as? [String: Any]
        } catch {
            return nil
        }
    }
}
