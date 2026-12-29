import Darwin
import DiskArbitration
import Foundation
import IOKit
import IOKit.storage

// MARK: - Disk Backend Protocol

struct DiskOperationResult: Equatable {
    let succeeded: Bool
    let failureClass: EjectFailureClass?
    let details: String
    let dissenter: DissenterHint?
    /// True ONLY when an OS Disk Arbitration request was submitted and timed out before its
    /// callback arrived (ownership lock has been transferred until late completion).
    let callbackPending: Bool

    init(
        succeeded: Bool,
        failureClass: EjectFailureClass?,
        details: String,
        dissenter: DissenterHint?,
        callbackPending: Bool = false
    ) {
        self.succeeded = succeeded
        self.failureClass = failureClass
        self.details = details
        self.dissenter = dissenter
        self.callbackPending = callbackPending
    }
}

enum AttachmentStatus: Equatable {
    case present(Drive)
    case disconnected
    case replaced(Drive)
}

protocol DiskLockToken: AnyObject {
    func release()
    /// Atomically transfers underlying lock ownership to a new token without releasing the OS lock,
    /// leaving `self.release()` as a no-op.
    func transferOwnership() -> DiskLockToken
}

protocol DiskBackend {
    func mountedExternalDrives() -> [Drive]
    func resolveIdentity(forBSDName bsdName: String) -> DriveIdentity?
    func resolveUnmountedDrive(forBSDName bsdName: String) -> Drive?
    func verifyAttachment(for original: Drive) -> AttachmentStatus
    func acquireLock(for drive: Drive) -> DiskLockToken?
    func hasUnresolvedTimedOutRequests() -> Bool
    func isDiskPendingTimeout(_ drive: Drive) -> Bool
    func waitForUnresolvedTimedOutRequests(timeout: TimeInterval?, isCancelled: () -> Bool) -> Bool
    /// Non-force whole-disk unmount verified immediately before submission to Disk Arbitration.
    func unmountWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult
    /// Non-force physical eject verified immediately before submission to Disk Arbitration.
    func ejectWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult
}

// MARK: - Cross-Process File Lock

final class FileLockToken: DiskLockToken {
    private var diskFD: Int32
    private var gateFD: Int32
    private let lock = NSLock()

    init(diskFD: Int32, gateFD: Int32) {
        self.diskFD = diskFD
        self.gateFD = gateFD
    }

    func transferOwnership() -> DiskLockToken {
        lock.lock()
        let d = diskFD
        let g = gateFD
        diskFD = -1
        gateFD = -1
        lock.unlock()
        return FileLockToken(diskFD: d, gateFD: g)
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        if diskFD >= 0 {
            _ = flock(diskFD, LOCK_UN)
            close(diskFD)
            diskFD = -1
        }
        if gateFD >= 0 {
            _ = flock(gateFD, LOCK_UN)
            close(gateFD)
            gateFD = -1
        }
    }

    deinit {
        release()
    }
}

final class DACallbackBox {
    let semaphore = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    var status: Int32 = 0
    var message: String?
    var dissented = false
    private var completed = false
    private var onLateCompletion: (() -> Void)?

    func markCompleted() {
        stateLock.lock()
        if completed {
            stateLock.unlock()
            return
        }
        completed = true
        let handler = onLateCompletion
        onLateCompletion = nil
        stateLock.unlock()
        semaphore.signal()
        handler?()
    }

    func installLateCompletion(_ handler: @escaping () -> Void) {
        stateLock.lock()
        if completed {
            stateLock.unlock()
            handler()
            return
        }
        onLateCompletion = handler
        stateLock.unlock()
    }
}

/// Authoritative snapshot of mounted external disks plus any disk-backed local mounts whose
/// DiskArbitration/IOKit ownership could not be resolved cleanly.
struct ExternalDriveSnapshot: Equatable {
    let drives: [Drive]
    /// Whole-disk BSD names that had an unresolved local mount, or `nil` if the mount table itself failed.
    let unresolvedMountBSDs: Set<String>
    let hasUnresolvedDiskMount: Bool

    func isUnresolved(forPhysicalBSD bsd: String) -> Bool {
        hasUnresolvedDiskMount || unresolvedMountBSDs.contains(bsd)
    }
}

/// Pure, unit-testable evaluator for a raw mount-table count and snapshot.
/// On Darwin, `getmntinfo_r_np` returns `0` on error (never negative), and `/` is always mounted,
/// so `rawCount <= 0` MUST always be treated as an unavailable mount table (fail closed).
func interpretMountTableCount(_ rawCount: Int32) -> Bool {
    rawCount > 0
}

// MARK: - Live macOS DiskArbitration + IOKit Backend

private let daDisappearCallback: DADiskDisappearedCallback = { _, ctx in
    guard let ctx = ctx else { return }
    let b = Unmanaged<DACallbackBox>.fromOpaque(ctx).takeUnretainedValue()
    b.markCompleted()
}

/// Keeps a timed-out Disk Arbitration session alive and scheduled on its dispatch queue,
/// along with the transferred per-disk + gate lock token, until the late DA callback arrives
/// or the disk disappears. Teardown is serialized on `queue.async` AFTER the current DA callback
/// batch finishes, unregistering the disappearance callback before releasing its context.
private final class PendingDATimeoutState {
    let session: DASession?
    let queue: DispatchQueue?
    let lockToken: DiskLockToken?
    let identity: DriveIdentity
    let watchContext: UnsafeMutableRawPointer?

    init(
        session: DASession?,
        queue: DispatchQueue?,
        lockToken: DiskLockToken?,
        identity: DriveIdentity,
        watchContext: UnsafeMutableRawPointer?
    ) {
        self.session = session
        self.queue = queue
        self.lockToken = lockToken
        self.identity = identity
        self.watchContext = watchContext
    }

    func tearDownSerialized(onFinished: @escaping () -> Void) {
        let s = session
        let q = queue
        let tok = lockToken
        let wCtx = watchContext

        let finishBlock = {
            if let s = s {
                if let ctx = wCtx {
                    DAUnregisterCallback(s, unsafeBitCast(daDisappearCallback, to: UnsafeMutableRawPointer.self), ctx)
                }
                DASessionSetDispatchQueue(s, nil)
            }
            if let ctx = wCtx {
                Unmanaged<DACallbackBox>.fromOpaque(ctx).release()
            }
            tok?.release()
            onFinished()
        }

        if let q = q {
            // Serialize teardown onto the DA queue strictly AFTER any currently executing DA
            // callback batch finishes, and ONLY remove the pending entry after unregistering,
            // unscheduling, releasing the context, and unlocking!
            q.async(execute: finishBlock)
        } else {
            finishBlock()
        }
    }
}

final class LiveDiskBackend: DiskBackend {
    private let lockDir: URL
    private let pendingLock = NSLock()
    private var unresolvedTimedOutDisks: [String: PendingDATimeoutState] = [:]
    /// Invoked after a timed-out DA request finishes serialized teardown & unlock so the GUI
    /// reconciles pending recovery state even if the mounted volume list did not change.
    var onPendingTimeoutResolved: (() -> Void)?

    init(lockDir: URL? = nil) {
        if let custom = lockDir {
            self.lockDir = custom
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.lockDir = caches
                .appendingPathComponent(AppInfo.bundleIdentifier, isDirectory: true)
                .appendingPathComponent("locks", isDirectory: true)
        }
    }

    func hasUnresolvedTimedOutRequests() -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return !unresolvedTimedOutDisks.isEmpty
    }

    func isDiskPendingTimeout(_ drive: Drive) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        return unresolvedTimedOutDisks[drive.identity.lockKey] != nil
    }

    func waitForUnresolvedTimedOutRequests(timeout: TimeInterval?, isCancelled: () -> Bool = { false }) -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        while hasUnresolvedTimedOutRequests() && !isCancelled() {
            if let limit = timeout, (ProcessInfo.processInfo.systemUptime - start) >= limit {
                break
            }
            usleep(100_000)
        }
        return !hasUnresolvedTimedOutRequests()
    }

    /// Transfers BOTH the caller's exclusive per-disk lock and shared gate lock (with zero unlock gap!)
    /// and keeps the `DASession` + `DispatchQueue` scheduled and retained until the late callback
    /// fires or the original disk disappears. Teardown runs serialized on `queue.async`.
    func retainPendingTimeout(
        for drive: Drive,
        box: DACallbackBox,
        session: DASession?,
        queue: DispatchQueue?,
        callerLock: DiskLockToken?
    ) {
        let key = drive.identity.lockKey
        let transferredLock = callerLock?.transferOwnership()
        var watchCtx: UnsafeMutableRawPointer?

        if let s = session {
            let matchDict = [kDADiskDescriptionMediaBSDNameKey as String: drive.id] as CFDictionary
            let ctx = Unmanaged.passRetained(box).toOpaque()
            watchCtx = ctx
            DARegisterDiskDisappearedCallback(s, matchDict, daDisappearCallback, ctx)
        }

        let state = PendingDATimeoutState(
            session: session,
            queue: queue,
            lockToken: transferredLock,
            identity: drive.identity,
            watchContext: watchCtx
        )

        pendingLock.lock()
        unresolvedTimedOutDisks[key] = state
        pendingLock.unlock()

        box.installLateCompletion { [weak self] in
            guard let self = self else { return }
            self.pendingLock.lock()
            let current = self.unresolvedTimedOutDisks[key]
            self.pendingLock.unlock()
            // Keep the pending entry present until AFTER serialized queue teardown has
            // unregistered the callback, unscheduled the session, released watchContext, and
            // unlocked BOTH file locks!
            current?.tearDownSerialized { [weak self] in
                guard let self = self else { return }
                self.pendingLock.lock()
                self.unresolvedTimedOutDisks.removeValue(forKey: key)
                let notify = self.onPendingTimeoutResolved
                self.pendingLock.unlock()
                notify?()
            }
        }
    }

    /// Returns external drives suitable for menu / CLI discovery (at least one volume mounted under `/Volumes/`,
    /// excluding private Xcode Simulator runtime mounts while keeping all sibling mounts on those disks).
    func mountedExternalDrives() -> [Drive] {
        enumerateExternalDrives(requireVolumesMount: true)?.drives ?? []
    }

    /// Resolves the physical whole disk(s) backing the active macOS startup volume (`/`).
    /// Requires a verified physical-store IOKit traversal; returns `[]` on invalidation or
    /// missing physical stores so callers fail closed.
    private func startupPhysicalWholeDisks(session: DASession) -> Set<String> {
        guard let rootDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: "/") as CFURL) else {
            return []
        }
        guard case .resolved(let stores) = resolvePhysicalWholeDisks(for: rootDisk), !stores.isEmpty else {
            return []
        }
        var result = Set(stores)
        if let daWhole = DADiskCopyWholeDisk(rootDisk),
           let desc = DADiskCopyDescription(daWhole) as? [String: Any],
           let bsd = desc[kDADiskDescriptionMediaBSDNameKey as String] as? String
        {
            result.insert(bsd)
        }
        return result
    }

    /// Enumerates external/removable/ejectable disks with mounted local volumes.
    /// Returns `nil` when `getmntinfo_r_np` fails (`count <= 0`) so callers fail closed.
    /// Resolves physical disk ownership BEFORE any path filtering so custom mounts under
    /// `/System/Volumes/Data/...` belonging to an external disk are never omitted from safety checks.
    private func enumerateExternalDrives(requireVolumesMount: Bool) -> ExternalDriveSnapshot? {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        let bootDisks = startupPhysicalWholeDisks(session: session)
        // Fail closed if the active startup disk cannot be resolved.
        guard !bootDisks.isEmpty else { return nil }

        // Thread-safe mount table snapshot (`getmntinfo_r_np` returns 0 on error on Darwin).
        var mountsPtr: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mountsPtr, MNT_NOWAIT)
        guard interpretMountTableCount(count), let mounts = mountsPtr else { return nil }
        defer { free(mounts) }

        struct DiskBucket {
            var physicalBSD: String
            var devicePath: String?
            var mediaUUID: String?
            var appearanceTime: Double?
            var mediaName: String?
            var protocolName: String?
            var topology: DiskTopology = .singleStore
            var hasVolumeUnderVolumes: Bool = false
            var volumes: [Volume] = []
        }

        var buckets: [String: DiskBucket] = [:]
        var multiStorePhysicalDisks = Set<String>()
        var unresolvedMountBSDs = Set<String>()
        var hasUnresolvedDiskMount = false

        for i in 0..<Int(count) {
            let fs = mounts[i]
            let isLocal = (UInt32(fs.f_flags) & UInt32(MNT_LOCAL)) != 0
            guard isLocal else { continue }

            let devFromName = withUnsafePointer(to: fs.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            // Only disk-backed mounts (`/dev/disk...`) can belong to a physical disk.
            guard devFromName.hasPrefix("/dev/disk") else { continue }

            let mountPath = withUnsafePointer(to: fs.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }

            let mountURL = URL(fileURLWithPath: mountPath)
            guard let volDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, mountURL as CFURL),
                  let volDesc = DADiskCopyDescription(volDisk) as? [String: Any]
            else {
                if let bsd = wholeDiskBSDName(of: devFromName) {
                    if !bootDisks.contains(bsd) {
                        unresolvedMountBSDs.insert(bsd)
                        hasUnresolvedDiskMount = true
                    }
                } else {
                    hasUnresolvedDiskMount = true
                }
                continue
            }

            if let isNetwork = volDesc[kDADiskDescriptionVolumeNetworkKey as String] as? Bool, isNetwork {
                continue
            }

            let resolvedStores = resolvePhysicalWholeDisks(for: volDisk)
            let physicalDisks: [String]
            let storeTopoUnknown: Bool
            switch resolvedStores {
            case .resolved(let list):
                physicalDisks = list
                storeTopoUnknown = list.isEmpty
            case .invalidated:
                physicalDisks = []
                storeTopoUnknown = true
                if let bsd = wholeDiskBSDName(of: devFromName) {
                    unresolvedMountBSDs.insert(bsd)
                }
                hasUnresolvedDiskMount = true
            }

            // Explicitly exclude the active startup disk (even when booted from an external SSD).
            if !physicalDisks.isEmpty && physicalDisks.allSatisfy({ bootDisks.contains($0) }) {
                continue
            }

            let isMultiStore = physicalDisks.count > 1
            if isMultiStore {
                multiStorePhysicalDisks.formUnion(physicalDisks)
            }

            let wholeBSD: String
            if let firstPhysical = physicalDisks.first {
                wholeBSD = firstPhysical
            } else if let daWhole = DADiskCopyWholeDisk(volDisk),
                      let daWholeDesc = DADiskCopyDescription(daWhole) as? [String: Any],
                      let bsd = daWholeDesc[kDADiskDescriptionMediaBSDNameKey as String] as? String
            {
                wholeBSD = bsd
            } else {
                if let bsd = wholeDiskBSDName(of: devFromName) {
                    unresolvedMountBSDs.insert(bsd)
                }
                hasUnresolvedDiskMount = true
                continue
            }

            if bootDisks.contains(wholeBSD) {
                continue
            }

            guard let wholeDisk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, wholeBSD) else {
                unresolvedMountBSDs.insert(wholeBSD)
                hasUnresolvedDiskMount = true
                continue
            }
            let wholeDesc = (DADiskCopyDescription(wholeDisk) as? [String: Any]) ?? volDesc

            let isInternal = (wholeDesc[kDADiskDescriptionDeviceInternalKey as String] as? Bool)
                ?? (volDesc[kDADiskDescriptionDeviceInternalKey as String] as? Bool)
                ?? false
            let isRemovable = (wholeDesc[kDADiskDescriptionMediaRemovableKey as String] as? Bool)
                ?? (volDesc[kDADiskDescriptionMediaRemovableKey as String] as? Bool)
                ?? false
            let isEjectable = (wholeDesc[kDADiskDescriptionMediaEjectableKey as String] as? Bool)
                ?? (volDesc[kDADiskDescriptionMediaEjectableKey as String] as? Bool)
                ?? false

            guard !isInternal || isRemovable || isEjectable else { continue }

            let volName = (volDesc[kDADiskDescriptionVolumeNameKey as String] as? String)
                ?? mountURL.lastPathComponent
            let volBSD = (volDesc[kDADiskDescriptionMediaBSDNameKey as String] as? String) ?? ""
            let volUUID = uuidString(volDesc[kDADiskDescriptionVolumeUUIDKey as String])

            let capValues = try? mountURL.resourceValues(forKeys: [
                .volumeTotalCapacityKey,
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ])
            let totalBytes: Int64? = capValues?.volumeTotalCapacity.map { Int64($0) }
            let availBytes: Int64? = capValues?.volumeAvailableCapacityForImportantUsage
                ?? capValues?.volumeAvailableCapacity.map { Int64($0) }

            let volume = Volume(
                name: volName,
                path: mountPath,
                bsdName: volBSD,
                volumeUUID: volUUID,
                fsidVal0: fs.f_fsid.val.0,
                fsidVal1: fs.f_fsid.val.1,
                totalCapacityBytes: totalBytes,
                availableCapacityBytes: availBytes
            )

            let detectedTopology: DiskTopology
            if isMultiStore {
                detectedTopology = .multiStore
            } else if storeTopoUnknown {
                detectedTopology = .unknown
            } else {
                detectedTopology = inspectTopology(forWholeDisk: wholeDisk)
            }

            var bucket = buckets[wholeBSD] ?? DiskBucket(
                physicalBSD: wholeBSD,
                devicePath: wholeDesc[kDADiskDescriptionDevicePathKey as String] as? String,
                mediaUUID: uuidString(wholeDesc[kDADiskDescriptionMediaUUIDKey as String]),
                appearanceTime: (wholeDesc["DAAppearanceTime"] as? NSNumber)?.doubleValue,
                mediaName: wholeDesc[kDADiskDescriptionMediaNameKey as String] as? String,
                protocolName: wholeDesc[kDADiskDescriptionDeviceProtocolKey as String] as? String,
                topology: detectedTopology,
                hasVolumeUnderVolumes: false,
                volumes: []
            )
            if mountPath.hasPrefix("/Volumes/") {
                bucket.hasVolumeUnderVolumes = true
            }
            if detectedTopology != .singleStore {
                bucket.topology = detectedTopology == .multiStore ? .multiStore : (bucket.topology == .multiStore ? .multiStore : .unknown)
            }
            if !bucket.volumes.contains(volume) {
                bucket.volumes.append(volume)
            }
            buckets[wholeBSD] = bucket
        }

        for bsd in multiStorePhysicalDisks {
            if var b = buckets[bsd] {
                b.topology = .multiStore
                buckets[bsd] = b
            }
        }

        let selectedBuckets = requireVolumesMount
            ? buckets.values.filter(\.hasVolumeUnderVolumes)
            : Array(buckets.values)

        let drives = selectedBuckets
            .map { b in
                let sortedVolumes = b.volumes.sorted {
                    $0.name.localizedStandardCompare($1.name) == .orderedAscending
                }
                let identity = DriveIdentity(
                    bsdName: b.physicalBSD,
                    devicePath: b.devicePath,
                    mediaUUID: b.mediaUUID,
                    appearanceTime: b.appearanceTime,
                    volumeUUIDs: sortedVolumes.compactMap(\.volumeUUID).sorted()
                )
                return Drive(
                    id: b.physicalBSD,
                    identity: identity,
                    volumes: sortedVolumes,
                    mediaName: b.mediaName,
                    protocolName: b.protocolName,
                    topology: b.topology
                )
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return ExternalDriveSnapshot(
            drives: drives,
            unresolvedMountBSDs: unresolvedMountBSDs,
            hasUnresolvedDiskMount: hasUnresolvedDiskMount
        )
    }

    func resolveIdentity(forBSDName bsdName: String) -> DriveIdentity? {
        if let mounted = mountedExternalDrives().first(where: { $0.id == bsdName }) {
            return mounted.identity
        }
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any]
        else { return nil }

        let id = DriveIdentity(
            bsdName: bsdName,
            devicePath: desc[kDADiskDescriptionDevicePathKey as String] as? String,
            mediaUUID: uuidString(desc[kDADiskDescriptionMediaUUIDKey as String]),
            appearanceTime: (desc["DAAppearanceTime"] as? NSNumber)?.doubleValue,
            volumeUUIDs: []
        )
        return id.hasStrongIdentity ? id : nil
    }

    func resolveUnmountedDrive(forBSDName bsdName: String) -> Drive? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any]
        else { return nil }

        // Fail closed if the active startup disk cannot be resolved, and never target it.
        let bootDisks = startupPhysicalWholeDisks(session: session)
        guard !bootDisks.isEmpty, !bootDisks.contains(bsdName) else {
            return nil
        }

        let isWhole = (desc[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? false
        guard isWhole else { return nil }

        // Reject synthesized APFS containers (`AppleAPFSMedia`) and CoreStorage logical disks.
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return nil }
        defer { IOObjectRelease(media) }
        var clsBuf = [CChar](repeating: 0, count: 128)
        guard IOObjectGetClass(media, &clsBuf) == KERN_SUCCESS else { return nil }
        let cls = String(cString: clsBuf)
        if cls == "AppleAPFSMedia" || cls == "CoreStorageLogical" {
            return nil
        }

        // Reject any disk that currently has ANY mounted local volume (including Simulator runtimes
        // mounted outside `/Volumes/` or mounted external drives).
        if hasAnyMountedVolume(onPhysicalBSD: bsdName, session: session) {
            return nil
        }

        let isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? true
        let isRemovable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        let isEjectable = (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
        guard !isInternal || isRemovable || isEjectable else { return nil }

        let id = DriveIdentity(
            bsdName: bsdName,
            devicePath: desc[kDADiskDescriptionDevicePathKey as String] as? String,
            mediaUUID: uuidString(desc[kDADiskDescriptionMediaUUIDKey as String]),
            appearanceTime: (desc["DAAppearanceTime"] as? NSNumber)?.doubleValue,
            volumeUUIDs: []
        )
        guard id.hasStrongIdentity else { return nil }

        let topo = inspectTopology(forWholeDisk: disk)
        return Drive(
            id: bsdName,
            identity: id,
            volumes: [],
            mediaName: desc[kDADiskDescriptionMediaNameKey as String] as? String,
            protocolName: desc[kDADiskDescriptionDeviceProtocolKey as String] as? String,
            topology: topo
        )
    }

    private func hasAnyMountedVolume(onPhysicalBSD bsdName: String, session: DASession) -> Bool {
        var mountsPtr: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mountsPtr, MNT_NOWAIT)
        // On Darwin, `getmntinfo_r_np` returns 0 on error (`/` is always mounted). Fail closed!
        guard interpretMountTableCount(count), let mounts = mountsPtr else { return true }
        defer { free(mounts) }

        let bootDisks = startupPhysicalWholeDisks(session: session)
        for i in 0..<Int(count) {
            let fs = mounts[i]
            let isLocal = (UInt32(fs.f_flags) & UInt32(MNT_LOCAL)) != 0
            guard isLocal else { continue }
            let devFromName = withUnsafePointer(to: fs.f_mntfromname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            // Only disk-backed mounts (`/dev/disk...`) can live on a physical disk; resolve
            // ownership BEFORE any path filtering so custom mounts under `/System/Volumes/Data/...`
            // belonging to `bsdName` are never missed!
            guard devFromName.hasPrefix("/dev/disk") else {
                continue
            }
            if wholeDiskBSDName(of: devFromName) == bsdName {
                return true
            }
            let path = withUnsafePointer(to: fs.f_mntonname) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            guard let volDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, URL(fileURLWithPath: path) as CFURL) else {
                // Skip unresolvable boot-disk system mounts if clearly on startup disk; otherwise fail closed!
                if let dBSD = wholeDiskBSDName(of: devFromName), bootDisks.contains(dBSD) {
                    continue
                }
                return true
            }
            if let daWhole = DADiskCopyWholeDisk(volDisk),
               let wDesc = DADiskCopyDescription(daWhole) as? [String: Any],
               let wBSD = wDesc[kDADiskDescriptionMediaBSDNameKey as String] as? String,
               wBSD == bsdName
            {
                return true
            }
            switch resolvePhysicalWholeDisks(for: volDisk) {
            case .resolved(let stores):
                if stores.contains(bsdName) { return true }
            case .invalidated:
                return true
            }
        }
        return false
    }

    enum WholeDiskProbeResult {
        case sessionFailed
        /// DA disk handle or description was unavailable. `ioMediaPresent` is the independent IOKit
        /// check for the BSD node (`false` = confirmed absent, `true` = still exists in kernel,
        /// `nil` = IOKit query itself could not determine).
        case descriptionUnavailable(ioMediaPresent: Bool?)
        case described(
            identity: DriveIdentity,
            topology: DiskTopology,
            hasMountedVolumes: Bool,
            mediaName: String?,
            protocolName: String?
        )
    }

    /// Pure helper for interpreting an `IOServiceGetMatchingServices` probe so kernel errors
    /// or invalidated iterators are NEVER mistaken for confirmed absence.
    /// Note: on macOS, `IOServiceGetMatchingServices` returns `KERN_SUCCESS` with `iterator == 0`
    /// (`IO_OBJECT_NULL`) when a lookup succeeds with zero matching services.
    static func interpretIOKitMatchingResult(
        kernResult: kern_return_t,
        iteratorIsNull: Bool,
        foundMatch: Bool,
        iteratorValid: Bool
    ) -> Bool? {
        guard kernResult == KERN_SUCCESS else { return nil }
        if iteratorIsNull { return false }
        if foundMatch { return true }
        return iteratorValid ? false : nil
    }

    /// Independent IOKit check for whether a BSD disk node still exists in the kernel registry.
    /// Uses `IOServiceGetMatchingServices` so lookup errors (`kr != KERN_SUCCESS`) and invalidated
    /// iterators return `nil` (indeterminate -> fail closed) rather than `false`.
    func ioMediaExists(forBSDName bsdName: String) -> Bool? {
        guard let matching = IOBSDNameMatching(kIOMainPortDefault, 0, bsdName) else {
            return nil
        }
        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return LiveDiskBackend.interpretIOKitMatchingResult(
                kernResult: kr, iteratorIsNull: true, foundMatch: false, iteratorValid: false
            )
        }
        if iterator == 0 {
            return LiveDiskBackend.interpretIOKitMatchingResult(
                kernResult: kr, iteratorIsNull: true, foundMatch: false, iteratorValid: true
            )
        }
        defer { IOObjectRelease(iterator) }
        let first = IOIteratorNext(iterator)
        if first != 0 {
            IOObjectRelease(first)
            return LiveDiskBackend.interpretIOKitMatchingResult(
                kernResult: kr, iteratorIsNull: false, foundMatch: true, iteratorValid: true
            )
        }
        let valid = IOIteratorIsValid(iterator) != 0
        return LiveDiskBackend.interpretIOKitMatchingResult(
            kernResult: kr, iteratorIsNull: false, foundMatch: false, iteratorValid: valid
        )
    }

    /// Pure attachment-classification core shared between live `verifyAttachment` and direct unit tests.
    /// Fails closed (`.present(topology: .unknown)`) whenever identity evidence or DA/IOKit probing is
    /// incomplete, requiring positive contradictory evidence for `.replaced` and independent IOKit
    /// confirmation of absence before reporting `.disconnected`.
    static func classifyAttachment(
        original: Drive,
        liveDrives: [Drive],
        wholeDiskProbe: () -> WholeDiskProbeResult
    ) -> AttachmentStatus {
        guard original.identity.hasStrongIdentity else {
            return .present(original.with(topology: .unknown))
        }

        if let exact = liveDrives.first(where: { $0.identity.matches(original.identity) }) {
            let preservedIdentity = original.identity.requireExactAttachment
                ? exact.identity.requiringExactAttachment()
                : exact.identity
            return .present(exact.with(
                identity: preservedIdentity,
                mediaKind: MediaKind.merge(live: exact.mediaKind, fallback: original.mediaKind),
                nestedParentDriveName: .some(original.nestedParentDriveName)
            ))
        }

        // If a mounted drive on the same BSD name has NO contradictory anchor (e.g. matching
        // mediaUUID while live appearanceTime is absent under strict mode), report inconclusive
        // rather than falsely claiming `.replaced`.
        if let sameBSDInconclusive = liveDrives.first(where: {
            $0.id == original.id && !original.identity.hasContradictoryAnchor(with: $0.identity)
        }) {
            return .present(sameBSDInconclusive.with(
                topology: .unknown,
                mediaKind: MediaKind.merge(live: sameBSDInconclusive.mediaKind, fallback: original.mediaKind),
                nestedParentDriveName: .some(original.nestedParentDriveName)
            ))
        }

        // Check the original whole-disk BSD entry BEFORE checking mount-path reuse on other disks!
        // Otherwise, if `original` is still attached and unmounted while a different disk mounts at
        // the same `/Volumes/<Name>` path, we would falsely report `.replaced` and lose recovery.
        switch wholeDiskProbe() {
        case .sessionFailed:
            return .present(original.with(topology: .unknown))

        case .descriptionUnavailable(let ioMediaPresent):
            // Only treat the whole disk as absent when IOKit independently confirms the BSD node
            // no longer exists. If the device still exists in IOKit (or IOKit could not verify),
            // a missing DA description is inconclusive — NEVER `.disconnected` or `.replaced`!
            guard ioMediaPresent == false else {
                return .present(original.with(topology: .unknown))
            }

        case .described(let liveIdentity, let liveTopology, let hasMountedVolumes, let mediaName, let protocolName):
            if original.identity.matches(liveIdentity) {
                if hasMountedVolumes {
                    return .present(original.with(topology: .unknown))
                }
                let effectiveTopology: DiskTopology = (original.topology != .singleStore) ? original.topology : liveTopology
                let liveProtocol = protocolName ?? original.protocolName
                let mergedKind = MediaKind.merge(
                    live: MediaKind.infer(protocolName: liveProtocol),
                    fallback: original.mediaKind
                )
                return .present(original.with(
                    volumes: [],
                    protocolName: .some(liveProtocol),
                    topology: effectiveTopology,
                    mediaKind: mergedKind
                ))
            }
            if liveIdentity.hasStrongIdentity && original.identity.hasContradictoryAnchor(with: liveIdentity) {
                let replacement = Drive(
                    id: original.id,
                    identity: liveIdentity,
                    volumes: [],
                    mediaName: mediaName,
                    protocolName: protocolName,
                    topology: liveTopology
                )
                return .replaced(replacement)
            }
            // Disk node still exists at `original.id` without contradictory anchor evidence:
            // report inconclusive rather than falsely asserting `.disconnected` or `.replaced`.
            return .present(original.with(topology: .unknown))
        }

        // Reachable ONLY when IOKit independently confirmed `original.id` is absent from the kernel.
        // Require positive contradictory identity before claiming `.replaced` on mount-path reuse.
        let originalPaths = Set(original.volumes.map(\.path))
        if let replacement = liveDrives.first(where: { candidate in
            let overlaps = (candidate.id == original.id)
                || !candidate.volumes.filter({ originalPaths.contains($0.path) }).isEmpty
            return overlaps
                && candidate.identity.hasStrongIdentity
                && original.identity.hasContradictoryAnchor(with: candidate.identity)
        }) {
            return .replaced(replacement)
        }

        return .disconnected
    }

    func verifyAttachment(for original: Drive) -> AttachmentStatus {
        guard original.identity.hasStrongIdentity else {
            return .present(original.with(topology: .unknown))
        }

        // Use ONE authoritative, unfiltered external drive snapshot (`requireVolumesMount: false`).
        // Fail closed if `getmntinfo_r_np` failed (`count <= 0`) OR if any disk-backed mount could not
        // be resolved cleanly (which could belong to `original.id`!).
        guard let snapshot = enumerateExternalDrives(requireVolumesMount: false) else {
            return .present(original.with(topology: .unknown))
        }

        if snapshot.isUnresolved(forPhysicalBSD: original.id) {
            return .present(original.with(topology: .unknown))
        }

        return LiveDiskBackend.classifyAttachment(original: original, liveDrives: snapshot.drives) {
            guard let session = DASessionCreate(kCFAllocatorDefault) else {
                return .sessionFailed
            }
            guard let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, original.id),
                  let desc = DADiskCopyDescription(disk) as? [String: Any]
            else {
                return .descriptionUnavailable(ioMediaPresent: self.ioMediaExists(forBSDName: original.id))
            }
            let liveIdentity = DriveIdentity(
                bsdName: original.id,
                devicePath: desc[kDADiskDescriptionDevicePathKey as String] as? String,
                mediaUUID: self.uuidString(desc[kDADiskDescriptionMediaUUIDKey as String]),
                appearanceTime: (desc["DAAppearanceTime"] as? NSNumber)?.doubleValue,
                volumeUUIDs: []
            )
            let liveTopology = self.inspectTopology(forWholeDisk: disk)
            let mounted = self.hasAnyMountedVolume(onPhysicalBSD: original.id, session: session)
            return .described(
                identity: liveIdentity,
                topology: liveTopology,
                hasMountedVolumes: mounted,
                mediaName: desc[kDADiskDescriptionMediaNameKey as String] as? String,
                protocolName: desc[kDADiskDescriptionDeviceProtocolKey as String] as? String
            )
        }
    }

    func acquireLock(for drive: Drive) -> DiskLockToken? {
        // Refuse overlapping mutations while an earlier Disk Arbitration request on this disk
        // timed out and has not yet completed.
        pendingLock.lock()
        let hasPendingTimeout = unresolvedTimedOutDisks[drive.identity.lockKey] != nil
        pendingLock.unlock()
        guard !hasPendingTimeout else { return nil }

        try? FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)

        // 1. Acquire a shared lock on the global operation gate (`_operation_gate.lock`).
        // The installer (`build.sh`) acquires an EXCLUSIVE lock on this gate across shutdown
        // and bundle replacement, so no new eject can ever start during an upgrade!
        let gatePath = lockDir.appendingPathComponent("_operation_gate.lock").path
        let gateFD = open(gatePath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard gateFD >= 0 else { return nil }
        if flock(gateFD, LOCK_SH | LOCK_NB) != 0 {
            close(gateFD)
            return nil
        }

        // 2. Acquire the exclusive per-disk lock.
        let diskPath = lockDir.appendingPathComponent("\(drive.identity.lockKey).lock").path
        let diskFD = open(diskPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard diskFD >= 0 else {
            _ = flock(gateFD, LOCK_UN)
            close(gateFD)
            return nil
        }
        if flock(diskFD, LOCK_EX | LOCK_NB) != 0 {
            close(diskFD)
            _ = flock(gateFD, LOCK_UN)
            close(gateFD)
            return nil
        }
        return FileLockToken(diskFD: diskFD, gateFD: gateFD)
    }

    func unmountWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult {
        guard drive.identity.hasStrongIdentity else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Missing verified drive attachment identity.", dissenter: nil)
        }
        guard drive.topology == .singleStore else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Refusing to unmount multi-store or unknown-topology disk.", dissenter: nil)
        }

        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return DiskOperationResult(succeeded: false, failureClass: .unknown, details: "Failed to create DiskArbitration session.", dissenter: nil)
        }
        let queue = DispatchQueue(label: "io.github.bslisher.CastOff.daUnmount")
        DASessionSetDispatchQueue(session, queue)
        var keepSessionAliveForLateCallback = false
        defer {
            if !keepSessionAliveForLateCallback {
                DASessionSetDispatchQueue(session, nil)
            }
        }

        guard let physDisk = verifiedDADisk(for: drive.identity, session: session) else {
            return DiskOperationResult(succeeded: false, failureClass: .disconnected, details: "Original disk attachment is no longer present.", dissenter: nil)
        }
        guard inspectTopology(forWholeDisk: physDisk) == .singleStore else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Refusing to unmount multi-store or unknown-topology disk.", dissenter: nil)
        }

        // Snapshot expected volume membership & container targets; fail closed if any mounted
        // volume cannot be resolved or mismatches its expected UUID/physical store.
        let initialTargets: [(bsd: String, expectedMemberTokens: Set<String>)]
        switch buildVerifiedUnmountTargets(for: drive, session: session) {
        case .failed(let opErr):
            return opErr
        case .ready(let list):
            initialTargets = list
        }

        for entry in initialTargets {
            // Re-verify physical attachment, single-store topology, AND fresh volume membership
            // immediately before submitting EVERY DADiskUnmount request (both containers AND physical disk)!
            guard let livePhys = verifiedDADisk(for: drive.identity, session: session),
                  inspectTopology(forWholeDisk: livePhys) == .singleStore
            else {
                return DiskOperationResult(succeeded: false, failureClass: .disconnected, details: "Drive attachment or topology changed before unmount.", dissenter: nil)
            }

            // Fail closed if fresh inventory is unavailable or disk was replaced/disconnected!
            let liveNow: Drive
            switch verifyAttachment(for: drive) {
            case .present(let d):
                liveNow = d
            case .replaced:
                return DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Drive was replaced before unmount.", dissenter: nil)
            case .disconnected:
                return DiskOperationResult(succeeded: false, failureClass: .disconnected, details: "Drive disconnected before unmount.", dissenter: nil)
            }
            guard liveNow.topology == .singleStore else {
                return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Drive topology changed before unmount.", dissenter: nil)
            }

            let targetDisk: DADisk
            if entry.bsd == drive.id {
                // Re-verify ALL mounted volumes on the physical disk match the approved member tokens!
                let liveTokens = Set(liveNow.volumes.map(volumeMemberToken))
                guard liveTokens.isSubset(of: entry.expectedMemberTokens) else {
                    return DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Volume membership on \(drive.id) changed before unmount.", dissenter: nil)
                }
                targetDisk = livePhys
            } else {
                guard let containerDisk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, entry.bsd) else {
                    continue
                }
                guard case .resolved(let stores) = resolvePhysicalWholeDisks(for: containerDisk),
                      stores == [drive.id]
                else {
                    return DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Container \(entry.bsd) no longer maps exclusively to \(drive.id).", dissenter: nil)
                }
                let liveContainerVols = liveNow.volumes.filter { vol in
                    wholeDiskBSDName(of: vol.bsdName) == entry.bsd
                }
                let liveTokens = Set(liveContainerVols.map(volumeMemberToken))
                guard liveTokens.isSubset(of: entry.expectedMemberTokens) else {
                    return DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Volume membership on \(entry.bsd) changed before unmount.", dissenter: nil)
                }
                targetDisk = containerDisk
            }

            let box = DACallbackBox()
            let ctx = Unmanaged.passRetained(box).toOpaque()
            DADiskUnmount(targetDisk, DADiskUnmountOptions(kDADiskUnmountOptionWhole), { _, dissenter, context in
                guard let context = context else { return }
                let b = Unmanaged<DACallbackBox>.fromOpaque(context).takeRetainedValue()
                if let d = dissenter {
                    b.dissented = true
                    b.status = DADissenterGetStatus(d)
                    b.message = DADissenterGetStatusString(d) as String?
                }
                b.markCompleted()
            }, ctx)

            var callbackArrived = (box.semaphore.wait(timeout: .now() + .seconds(30)) == .success)
            if !callbackArrived {
                let graceEnd = ProcessInfo.processInfo.systemUptime + 5.0
                while ProcessInfo.processInfo.systemUptime < graceEnd {
                    if box.semaphore.wait(timeout: .now() + .milliseconds(250)) == .success {
                        callbackArrived = true
                        break
                    }
                }
            }

            if !callbackArrived {
                // Keep DASession + DispatchQueue scheduled AND transfer BOTH per-disk + gate locks
                // without an unlock gap until macOS delivers the late callback or the disk disappears!
                keepSessionAliveForLateCallback = true
                retainPendingTimeout(for: drive, box: box, session: session, queue: queue, callerLock: lock)
                return DiskOperationResult(
                    succeeded: false, failureClass: .timedOut,
                    details: "Timed out waiting for macOS to unmount \(drive.name); the OS request is still pending.",
                    dissenter: nil, callbackPending: true
                )
            }

            // Callback arrived (either within 30s or during the 5s grace window): consume its real result!
            if box.dissented {
                let fc = classifyDiskError(daStatus: box.status, statusString: box.message)
                if fc == .notMounted { continue }
                let msg = box.message ?? "Unmount of \(drive.name) was refused by macOS (status 0x\(String(UInt32(bitPattern: box.status), radix: 16)))."
                return DiskOperationResult(succeeded: false, failureClass: fc, details: msg, dissenter: nil)
            }
        }

        return DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)
    }

    private func volumeMemberToken(_ vol: Volume) -> String {
        if let uuid = vol.volumeUUID, !uuid.isEmpty {
            return "uuid:\(uuid)"
        }
        return "fs:\(vol.bsdName):\(vol.fsidVal0):\(vol.fsidVal1)"
    }

    private enum UnmountTargetBuildResult {
        case ready([(bsd: String, expectedMemberTokens: Set<String>)])
        case failed(DiskOperationResult)
    }

    private func buildVerifiedUnmountTargets(
        for drive: Drive,
        session: DASession
    ) -> UnmountTargetBuildResult {
        guard case .present(let refreshed) = verifyAttachment(for: drive) else {
            return .failed(DiskOperationResult(succeeded: false, failureClass: .disconnected, details: "Drive attachment is no longer present.", dissenter: nil))
        }
        guard refreshed.topology == .singleStore else {
            return .failed(DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Refusing to unmount multi-store or unknown-topology disk.", dissenter: nil))
        }

        var tokensByContainer: [String: Set<String>] = [:]
        var allTokens = Set<String>()
        var order: [String] = []

        for vol in refreshed.volumes {
            let url = URL(fileURLWithPath: vol.path) as CFURL
            guard let volDisk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url),
                  let volDesc = DADiskCopyDescription(volDisk) as? [String: Any]
            else {
                return .failed(DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Could not resolve mounted volume \(vol.path) before unmount.", dissenter: nil))
            }
            if let expectedVolUUID = vol.volumeUUID {
                let liveVolUUID = uuidString(volDesc[kDADiskDescriptionVolumeUUIDKey as String])
                guard liveVolUUID == expectedVolUUID else {
                    return .failed(DiskOperationResult(succeeded: false, failureClass: .replaced, details: "Volume at \(vol.path) changed before unmount.", dissenter: nil))
                }
            }
            guard case .resolved(let physStores) = resolvePhysicalWholeDisks(for: volDisk),
                  physStores == [drive.id]
            else {
                return .failed(DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Volume \(vol.name) topology changed or spans multiple physical stores.", dissenter: nil))
            }
            guard let containerWhole = DADiskCopyWholeDisk(volDisk),
                  let cDesc = DADiskCopyDescription(containerWhole) as? [String: Any],
                  let cBSD = cDesc[kDADiskDescriptionMediaBSDNameKey as String] as? String
            else {
                return .failed(DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Could not resolve whole-disk container for \(vol.name).", dissenter: nil))
            }

            let tok = volumeMemberToken(vol)
            allTokens.insert(tok)
            if tokensByContainer[cBSD] == nil {
                tokensByContainer[cBSD] = []
                order.append(cBSD)
            }
            tokensByContainer[cBSD]?.insert(tok)
        }

        if tokensByContainer[drive.id] == nil {
            tokensByContainer[drive.id] = allTokens
            order.append(drive.id)
        } else {
            tokensByContainer[drive.id]?.formUnion(allTokens)
        }

        return .ready(order.map { ($0, tokensByContainer[$0] ?? []) })
    }

    /// Non-force physical eject using the verified DiskArbitration `DADisk` handle.
    func ejectWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult {
        guard drive.identity.hasStrongIdentity else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Missing verified drive attachment identity.", dissenter: nil)
        }
        guard drive.topology == .singleStore else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Refusing to eject multi-store or unknown-topology disk.", dissenter: nil)
        }

        guard let session = DASessionCreate(kCFAllocatorDefault) else {
            return DiskOperationResult(succeeded: false, failureClass: .unknown, details: "Failed to create DiskArbitration session.", dissenter: nil)
        }
        let queue = DispatchQueue(label: "io.github.bslisher.CastOff.daEject")
        DASessionSetDispatchQueue(session, queue)
        var keepSessionAliveForLateCallback = false
        defer {
            if !keepSessionAliveForLateCallback {
                DASessionSetDispatchQueue(session, nil)
            }
        }

        guard let physDisk = verifiedDADisk(for: drive.identity, session: session) else {
            return DiskOperationResult(succeeded: false, failureClass: .disconnected, details: "Original disk attachment is no longer present.", dissenter: nil)
        }
        guard inspectTopology(forWholeDisk: physDisk) == .singleStore else {
            return DiskOperationResult(succeeded: false, failureClass: .unsupportedTopology, details: "Refusing to eject multi-store or unknown-topology disk.", dissenter: nil)
        }

        let box = DACallbackBox()
        let ctx = Unmanaged.passRetained(box).toOpaque()
        DADiskEject(physDisk, DADiskEjectOptions(kDADiskEjectOptionDefault), { _, dissenter, context in
            guard let context = context else { return }
            let b = Unmanaged<DACallbackBox>.fromOpaque(context).takeRetainedValue()
            if let d = dissenter {
                b.dissented = true
                b.status = DADissenterGetStatus(d)
                b.message = DADissenterGetStatusString(d) as String?
            }
            b.markCompleted()
        }, ctx)

        if box.semaphore.wait(timeout: .now() + .seconds(30)) == .timedOut {
            keepSessionAliveForLateCallback = true
            retainPendingTimeout(for: drive, box: box, session: session, queue: queue, callerLock: lock)
            return DiskOperationResult(
                succeeded: false, failureClass: .timedOut,
                details: "Timed out waiting for macOS to eject \(drive.name); the OS request is still pending — do not unplug yet.",
                dissenter: nil, callbackPending: true
            )
        }

        if box.dissented {
            let fc = classifyDiskError(daStatus: box.status, statusString: box.message)
            let msg = box.message ?? "macOS could not complete physical eject of \(drive.name) (status 0x\(String(UInt32(bitPattern: box.status), radix: 16)))."
            return DiskOperationResult(succeeded: false, failureClass: fc, details: msg, dissenter: nil)
        }

        return DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)
    }

    /// Walks DOWN the IOKit service plane from a physical whole disk to classify its topology
    /// independently of `/Volumes` mounts. Fails closed to `.unknown` on unavailable IOMedia or
    /// IOKit traversal errors, and detects APFS multi-store, CoreStorage, AND AppleRAID sets.
    private func inspectTopology(forWholeDisk disk: DADisk) -> DiskTopology {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return .unknown }
        defer { IOObjectRelease(media) }

        var visited = Set<UInt64>()
        var queue: [io_registry_entry_t] = [media]
        IOObjectRetain(media)

        while !queue.isEmpty {
            let entry = queue.removeFirst()
            defer { IOObjectRelease(entry) }
            var regID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &regID) == KERN_SUCCESS else {
                return .unknown
            }
            if !visited.insert(regID).inserted { continue }

            var clsBuf = [CChar](repeating: 0, count: 128)
            guard IOObjectGetClass(entry, &clsBuf) == KERN_SUCCESS else {
                return .unknown
            }
            let cls = String(cString: clsBuf)

            if cls.hasPrefix("AppleRAID") {
                return .multiStore
            }
            if cls == "AppleAPFSContainer" || cls == "AppleAPFSMedia" || cls == "CoreStorageLogical" {
                var pIter: io_iterator_t = 0
                guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &pIter) == KERN_SUCCESS else {
                    return .unknown
                }
                defer { IOObjectRelease(pIter) }
                var parentCount = 0
                var p = IOIteratorNext(pIter)
                while p != 0 {
                    parentCount += 1
                    IOObjectRelease(p)
                    p = IOIteratorNext(pIter)
                }
                guard IOIteratorIsValid(pIter) != 0 else { return .unknown }
                if parentCount > 1 { return .multiStore }
            }

            var cIter: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &cIter) == KERN_SUCCESS else {
                return .unknown
            }
            defer { IOObjectRelease(cIter) }
            var child = IOIteratorNext(cIter)
            while child != 0 {
                queue.append(child)
                child = IOIteratorNext(cIter)
            }
            guard IOIteratorIsValid(cIter) != 0 else { return .unknown }
        }
        return .singleStore
    }

    private func verifiedDADisk(for identity: DriveIdentity, session: DASession) -> DADisk? {
        guard identity.hasStrongIdentity,
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, identity.bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any]
        else { return nil }

        let live = DriveIdentity(
            bsdName: identity.bsdName,
            devicePath: desc[kDADiskDescriptionDevicePathKey as String] as? String,
            mediaUUID: uuidString(desc[kDADiskDescriptionMediaUUIDKey as String]),
            appearanceTime: (desc["DAAppearanceTime"] as? NSNumber)?.doubleValue,
            volumeUUIDs: []
        )
        return identity.matches(live) ? disk : nil
    }

    // MARK: - IOKit Physical Store Traversal

    private enum PhysicalStoreResolution {
        case resolved([String])
        case invalidated
    }

    /// Walks up the IOKit service plane from a mounted volume's `IOMedia` to find the rootmost
    /// physical whole-disk BSD name(s). Checks `IOIteratorIsValid` so an invalidated registry
    /// traversal propagates `.invalidated` instead of a partial single-store result.
    private func resolvePhysicalWholeDisks(for disk: DADisk) -> PhysicalStoreResolution {
        let media = DADiskCopyIOMedia(disk)
        guard media != 0 else { return .invalidated }
        defer { IOObjectRelease(media) }

        var physicalWholes = Set<String>()
        var visited = Set<UInt64>()
        var queue: [io_registry_entry_t] = [media]
        IOObjectRetain(media)

        while !queue.isEmpty {
            let entry = queue.removeFirst()
            defer { IOObjectRelease(entry) }

            var regID: UInt64 = 0
            guard IORegistryEntryGetRegistryEntryID(entry, &regID) == KERN_SUCCESS else {
                return .invalidated
            }
            if !visited.insert(regID).inserted { continue }

            var clsBuf = [CChar](repeating: 0, count: 128)
            guard IOObjectGetClass(entry, &clsBuf) == KERN_SUCCESS else {
                return .invalidated
            }
            let cls = String(cString: clsBuf)

            if let bsd = IORegistryEntryCreateCFProperty(entry, kIOBSDNameKey as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? String
            {
                let isWhole = (IORegistryEntryCreateCFProperty(entry, kIOMediaWholeKey as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Bool) ?? false
                if isWhole && cls != "AppleAPFSMedia" && cls != "CoreStorageLogical" {
                    physicalWholes.insert(bsd)
                }
            }

            var iter: io_iterator_t = 0
            guard IORegistryEntryGetParentIterator(entry, kIOServicePlane, &iter) == KERN_SUCCESS else {
                return .invalidated
            }
            defer { IOObjectRelease(iter) }
            var parent = IOIteratorNext(iter)
            while parent != 0 {
                queue.append(parent)
                parent = IOIteratorNext(iter)
            }
            guard IOIteratorIsValid(iter) != 0 else { return .invalidated }
        }

        // Only return `.resolved` when true physical whole-disk IOMedia store(s) were found.
        // Never substitute synthesized APFS/CoreStorage containers as verified physical stores!
        guard !physicalWholes.isEmpty else {
            return .invalidated
        }
        return .resolved(physicalWholes.sorted())
    }

    private func uuidString(_ value: Any?) -> String? {
        guard let value = value else { return nil }
        if let str = value as? String { return str }
        if CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() {
            let uuid = value as! CFUUID
            return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
        }
        return nil
    }
}

// MARK: - Live Disk Monitor (off-main-thread DA callback cache for menu bar UI)

final class DiskMonitor {
    private let backend: DiskBackend
    private let queue = DispatchQueue(label: "io.github.bslisher.CastOff.diskMonitor", qos: .utility)
    private let stateLock = NSLock()
    private var cachedDrives: [Drive] = []
    private var session: DASession?
    private var pendingRefresh: DispatchWorkItem?
    private let onChange: ([Drive]) -> Void

    init(backend: DiskBackend, onChange: @escaping ([Drive]) -> Void) {
        self.backend = backend
        self.onChange = onChange
    }

    var currentDrives: [Drive] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedDrives
    }

    func start() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.refreshNow()

            guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
            self.session = session
            let ctx = Unmanaged.passUnretained(self).toOpaque()

            DARegisterDiskAppearedCallback(session, nil, { _, ctx in
                guard let ctx = ctx else { return }
                Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue().scheduleRefresh()
            }, ctx)

            DARegisterDiskDisappearedCallback(session, nil, { _, ctx in
                guard let ctx = ctx else { return }
                Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue().scheduleRefresh()
            }, ctx)

            DARegisterDiskDescriptionChangedCallback(session, nil, nil, { _, _, ctx in
                guard let ctx = ctx else { return }
                Unmanaged<DiskMonitor>.fromOpaque(ctx).takeUnretainedValue().scheduleRefresh()
            }, ctx)

            DASessionSetDispatchQueue(session, self.queue)
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.pendingRefresh?.cancel()
            self.pendingRefresh = nil
            if let session = self.session {
                DASessionSetDispatchQueue(session, nil)
                self.session = nil
            }
        }
    }

    func triggerRefresh() {
        queue.async { [weak self] in
            self?.refreshNow()
        }
    }

    private func scheduleRefresh() {
        pendingRefresh?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.refreshNow()
        }
        pendingRefresh = item
        queue.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func refreshNow() {
        let fresh = backend.mountedExternalDrives()
        stateLock.lock()
        let changed = (fresh != cachedDrives)
        cachedDrives = fresh
        stateLock.unlock()

        if changed {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.onChange(fresh)
            }
        }
    }
}
