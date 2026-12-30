import Darwin
import DiskArbitration
import Foundation

// MARK: - Minimal Self-Contained Test Harness

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        print("ok    \(name)")
        passed += 1
    } else {
        print("FAIL  \(name)\(detail.isEmpty ? "" : ": \(detail)")")
        failed += 1
    }
}

private func checkEqual<T: Equatable>(_ name: String, _ actual: T, _ expected: T) {
    if actual == expected {
        print("ok    \(name)")
        passed += 1
    } else {
        print("FAIL  \(name): expected \(expected), got \(actual)")
        failed += 1
    }
}

// MARK: - Mocks for Deterministic Testing

final class FakeClock: MonotonicClock {
    var current: TimeInterval = 1000.0
    var sleepCalls: [TimeInterval] = []
    var onSleep: ((TimeInterval) -> Void)?

    func now() -> TimeInterval { current }

    func sleep(seconds: TimeInterval, isCancelled: () -> Bool) {
        if isCancelled() { return }
        sleepCalls.append(seconds)
        current += seconds
        onSleep?(seconds)
    }
}

final class FakeLockToken: DiskLockToken {
    var released = false
    func release() { released = true }
    func transferOwnership() -> DiskLockToken {
        let next = FakeLockToken()
        return next
    }
}

final class MockDiskBackend: DiskBackend {
    var drives: [Drive] = []
    var attachmentHandler: ((Drive) -> AttachmentStatus)?
    var allowLock = true
    var deniedLockIDs = Set<String>()
    var unmountResults: [DiskOperationResult] = []
    var ejectResults: [DiskOperationResult] = []
    var unmountCalls: [String] = []
    var ejectCalls: [String] = []
    var onUnmount: ((Drive) -> Void)?
    var onEject: ((Drive) -> Void)?
    var dissenterHint: DissenterHint?

    func mountedExternalDrives() -> [Drive] { drives }

    func resolveIdentity(forBSDName bsdName: String) -> DriveIdentity? {
        drives.first(where: { $0.id == bsdName })?.identity
    }

    func resolveUnmountedDrive(forBSDName bsdName: String) -> Drive? {
        drives.first(where: { $0.id == bsdName })
    }

    func verifyAttachment(for original: Drive) -> AttachmentStatus {
        if let handler = attachmentHandler {
            return handler(original)
        }
        guard original.identity.hasStrongIdentity else {
            return .present(original.with(topology: .unknown))
        }
        if let match = drives.first(where: { $0.identity.matches(original.identity) }) {
            return .present(match.with(
                mediaKind: MediaKind.merge(live: match.mediaKind, fallback: original.mediaKind),
                nestedParentDriveName: .some(original.nestedParentDriveName)
            ))
        }
        if let sameBSD = drives.first(where: { $0.id == original.id }) {
            if original.identity.hasContradictoryAnchor(with: sameBSD.identity) {
                return .replaced(sameBSD)
            }
            return .present(sameBSD.with(
                topology: .unknown,
                mediaKind: MediaKind.merge(live: sameBSD.mediaKind, fallback: original.mediaKind),
                nestedParentDriveName: .some(original.nestedParentDriveName)
            ))
        }
        return .disconnected
    }

    func acquireLock(for drive: Drive) -> DiskLockToken? {
        guard allowLock && !deniedLockIDs.contains(drive.id) else { return nil }
        return FakeLockToken()
    }

    func hasUnresolvedTimedOutRequests() -> Bool { false }
    func isDiskPendingTimeout(_ drive: Drive) -> Bool { false }
    func waitForUnresolvedTimedOutRequests(timeout: TimeInterval?, isCancelled: () -> Bool) -> Bool { true }

    var autoClearVolumesOnUnmount = true

    func unmountWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult {
        unmountCalls.append(drive.id)
        let res: DiskOperationResult
        if !unmountResults.isEmpty {
            res = unmountResults.removeFirst()
        } else {
            res = DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)
        }
        if res.succeeded && autoClearVolumesOnUnmount {
            drives = drives.map { d in
                d.id == drive.id
                    ? Drive(id: d.id, identity: d.identity, volumes: [], mediaName: d.mediaName, protocolName: d.protocolName, topology: d.topology)
                    : d
            }
        }
        onUnmount?(drive)
        return res
    }

    func ejectWholeDisk(for drive: Drive, lock: DiskLockToken?) -> DiskOperationResult {
        ejectCalls.append(drive.id)
        onEject?(drive)
        if !ejectResults.isEmpty {
            return ejectResults.removeFirst()
        }
        return DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)
    }
}

final class MockProcessInspector: ProcessInspecting {
    var uid: uid_t = 501
    var euid: uid_t = 501
    var scanHandler: (() -> LsofScanResult)?
    var processInfoByPID: [pid_t: LiveProcessInfo] = [:]
    var nestedImages: [NestedDiskImage] = []
    var nestedImagesComplete: Bool = true
    var tmState = TimeMachineState(
        status: .idle, isRunning: false, percent: nil,
        activeDestinationMountPoint: nil, targetsThisDrive: false, destinationMountPoints: []
    )
    var probeHandler: ((pid_t) -> HoldProbeResult)?

    func currentUID() -> uid_t { uid }
    func currentEUID() -> uid_t { euid }

    func scanOpenFiles(onVolumePaths paths: [String], isCancelled: () -> Bool) -> LsofScanResult {
        if let handler = scanHandler { return handler() }
        return LsofScanResult(processes: [], completeness: .completeForCurrentUser, diagnostics: [])
    }

    func inspectProcess(pid: pid_t, fallbackName: String?) -> LiveProcessInfo? {
        processInfoByPID[pid]
    }

    func probeProcessHold(pid: pid_t, volumePaths: [String], isCancelled: () -> Bool) -> HoldProbeResult {
        if let handler = probeHandler { return handler(pid) }
        return .holding(handles: [OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/x")])
    }

    func findNestedDiskImages(volumes: [Volume], isCancelled: () -> Bool) -> NestedImageScanResult {
        NestedImageScanResult(images: nestedImages, complete: nestedImagesComplete, diagnostic: nestedImagesComplete ? nil : "hdiutil failed")
    }

    func queryTimeMachineState(volumePaths: [String], isCancelled: () -> Bool) -> TimeMachineState {
        tmState
    }
}

final class MockProcessController: ProcessControlling {
    var terminatedPIDs: [pid_t] = []
    var quitAppPIDs: [pid_t] = []
    var finderClosedCalled = false
    var tmStopCalled = false

    var terminateResult: ((Holder, ProcessInstanceID, Bool) -> StopAttemptResult)?
    var quitAppResult: ((Holder, ProcessInstanceID) -> StopAttemptResult)?
    var finderCloseResult: (Bool, String?) = (true, nil)
    var tmStopResult: (Bool, String?) = (true, nil)

    func gracefullyTerminateProcess(
        holder: Holder,
        expectedInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        requireAppleSignedAllowlist: Bool,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult {
        if !verifyDriveStillValid() {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedIdentityChanged, detail: "Drive changed")
        }
        terminatedPIDs.append(expectedInstance.pid)
        if let handler = terminateResult {
            return handler(holder, expectedInstance, requireAppleSignedAllowlist)
        }
        return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .exited, detail: nil)
    }

    func gracefullyQuitGUIApp(
        holder: Holder,
        expectedAppInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult {
        if !verifyDriveStillValid() {
            return StopAttemptResult(pid: expectedAppInstance.pid, displayName: holder.displayName, method: "Quit", status: .skippedIdentityChanged, detail: "Drive changed")
        }
        quitAppPIDs.append(expectedAppInstance.pid)
        if let handler = quitAppResult {
            return handler(holder, expectedAppInstance)
        }
        return StopAttemptResult(pid: expectedAppInstance.pid, displayName: holder.displayName, method: "Quit", status: .exited, detail: nil)
    }

    func closeFinderWindows(onVolumePaths paths: [String], isCancelled: () -> Bool) -> (closed: Bool, error: String?) {
        finderClosedCalled = true
        return finderCloseResult
    }

    func stopTimeMachineBackup(timeout: TimeInterval, isCancelled: () -> Bool) -> (stopped: Bool, error: String?) {
        tmStopCalled = true
        return tmStopResult
    }
}

func makeDrive(
    bsd: String = "disk4",
    volName: String = "Backup",
    volPath: String = "/Volumes/Backup",
    mediaUUID: String? = "MEDIA-UUID-1",
    volUUID: String? = "VOL-UUID-1",
    devicePath: String? = "IOService:/USB/MEDIA-UUID-1",
    appearanceTime: Double? = 100.0,
    isMultiStore: Bool = false,
    topology: DiskTopology? = nil
) -> Drive {
    let vol = Volume(name: volName, path: volPath, bsdName: "\(bsd)s1", volumeUUID: volUUID, fsidVal0: 1, fsidVal1: 2)
    let id = DriveIdentity(
        bsdName: bsd,
        devicePath: devicePath,
        mediaUUID: mediaUUID,
        appearanceTime: appearanceTime,
        volumeUUIDs: volUUID.map { [$0] } ?? []
    )
    let resolvedTopo = topology ?? (isMultiStore ? .multiStore : .singleStore)
    return Drive(id: bsd, identity: id, volumes: [vol], mediaName: "Test SSD", protocolName: "USB", topology: resolvedTopo)
}

func makeInfo(
    pid: pid_t,
    uid: uid_t = 501,
    path: String,
    name: String,
    startSec: Int64 = 10,
    appleSigned: Bool = true,
    regularApp: Bool = false,
    quitEligible: Bool = false,
    appName: String? = nil,
    bundleID: String? = nil
) -> LiveProcessInfo {
    LiveProcessInfo(
        pid: pid, uid: uid, ppid: 1, startTimeSec: startSec, startTimeUsec: 0,
        executablePath: path, processName: name, isAppleSigned: appleSigned,
        runningAppName: appName, runningAppBundleID: bundleID,
        isRegularGUIApp: regularApp, isQuitEligibleApp: quitEligible || regularApp,
        owningAppPID: nil, owningAppName: nil, owningAppBundleID: nil, owningAppInstanceID: nil
    )
}

// MARK: - 1. Parser & CLI Tests

func testLsofParser() {
    let sample = "p1234\0cmdworker_shared\0u501\0\n"
        + "fcwd\0a \0tDIR\0n/Volumes/My Drive/sub folder\0\n"
        + "f3\0ar\0tREG\0n/Volumes/My Drive/hello world.txt\0\n"
        + "p5678\0cPreview\0u501\0\n"
        + "f4\0au\0tREG\0n/Volumes/My Drive/photo.jpg\0\n"
        + "ftxt\0a \0tREG\0n/Volumes/My Drive/mapped.bin\0\n"

    let parsed = parseLsofRecords(Data(sample.utf8))
    checkEqual("lsof parses 2 processes", parsed.count, 2)
    checkEqual("lsof first PID", parsed[0].pid, 1234)
    checkEqual("lsof first command", parsed[0].command, "mdworker_shared")
    checkEqual("lsof first handle count", parsed[0].handles.count, 2)
    check("lsof preserves cwd and spaces in path", parsed[0].handles[0].isCurrentDirectory && parsed[0].handles[0].path == "/Volumes/My Drive/sub folder")
    checkEqual("lsof read access mode", parsed[0].handles[1].accessMode, .read)
    check("lsof write access mode", parsed[1].handles[0].accessMode.isWriting)
    check("lsof detects mmap/txt", parsed[1].handles[1].isMemoryMapped)
}

func testDissenterAndMixedErrorClassifier() {
    let output = """
    Unmount of disk4 failed: at least one volume could not be unmounted
    Unmount was dissented by PID 924 (/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores)
    Dissenter parent PPID 1 (/sbin/launchd)
    """
    let hint = parseDissenter(output)
    check("dissenter parsed", hint != nil)
    checkEqual("dissenter PID", hint?.pid, 924)
    check("dissenter path captured", hint?.nameOrPath.hasSuffix("/mds_stores") == true)
    checkEqual("dissenter parent PPID", hint?.parentPID, 1)

    checkEqual("busy DA status", classifyDiskError(daStatus: Int32(bitPattern: 0xF8DA0002)), .busy)
    checkEqual("not permitted DA status", classifyDiskError(daStatus: Int32(bitPattern: 0xF8DA0008)), .permissionDenied)
    checkEqual("exclusive access DA status", classifyDiskError(daStatus: Int32(bitPattern: 0xF8DA0004)), .vetoed)
    checkEqual("encoded POSIX EIO -> .ioError", classifyDiskError(daStatus: Int32(0xC000 | EIO)), .ioError)
    checkEqual("encoded POSIX EACCES -> .permissionDenied", classifyDiskError(daStatus: Int32(0xC000 | EACCES)), .permissionDenied)
    checkEqual("encoded POSIX EPERM -> .permissionDenied", classifyDiskError(daStatus: Int32(0xC000 | EPERM)), .permissionDenied)
    checkEqual("encoded POSIX ETIMEDOUT -> .timedOut", classifyDiskError(daStatus: Int32(0xC000 | ETIMEDOUT)), .timedOut)
    checkEqual("encoded POSIX ENOENT -> .disconnected", classifyDiskError(daStatus: Int32(0xC000 | ENOENT)), .disconnected)
    checkEqual("cli busy dissented", classifyDiskError(cliOutput: "Unmount was dissented by PID 123 (tail)"), .busy)
    checkEqual("mixed message: permission wins over generic unmount", classifyDiskError(cliOutput: "Volume could not be unmounted: Permission denied"), .permissionDenied)
    checkEqual("mixed message: I/O error wins over generic unmount", classifyDiskError(cliOutput: "Volume failed to unmount: Input/output error"), .ioError)
    checkEqual("generic unmount error without busy evidence -> .unknown (NOT .busy)", classifyDiskError(cliOutput: "Unmount of disk4 failed: at least one volume could not be unmounted"), .unknown)
    checkEqual("timeout flag", classifyDiskError(cliOutput: "", timedOut: true), .timedOut)

    // Verify EjectFailureClass JSON encodes as plain snake_case strings, NOT `{"busy":{}}`!
    let encodedFC = String(decoding: try! JSONEncoder().encode(EjectFailureClass.permissionDenied), as: UTF8.self)
    checkEqual("EjectFailureClass JSON encodes as plain snake_case string", encodedFC, "\"permission_denied\"")
}

func testNestedImageAndTimeMachineParsers() {
    let plist: [String: Any] = [
        "images": [
            [
                "image-path": "/Volumes/Backup/archive.dmg",
                "system-entities": [
                    ["dev-entry": "/dev/disk9"],
                    ["dev-entry": "/dev/disk9s1", "mount-point": "/Volumes/Archive"]
                ]
            ],
            [
                "image-path": "/Volumes/Backup 2/other.dmg",
                "system-entities": [
                    ["dev-entry": "/dev/disk10"],
                    ["dev-entry": "/dev/disk10s1", "mount-point": "/Volumes/Other"]
                ]
            ]
        ]
    ]
    let data = try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    let found = (try? parseNestedDiskImages(fromHdiutilPlist: data, volumePaths: ["/Volumes/Backup"]).get()) ?? []
    checkEqual("nested image respects mount prefix boundary", found.count, 1)
    checkEqual("nested image BSD disk", found.first?.attachedWholeDiskBSD, "disk9")

    // Malformed hdiutil plist returns .failure (never mistaken for empty list!)
    if case .failure = parseNestedDiskImages(fromHdiutilPlist: Data("not a plist".utf8), volumePaths: ["/Volumes/Backup"]) {
        check("malformed hdiutil plist returns .failure", true)
    } else {
        check("malformed hdiutil plist returns .failure", false)
    }

    let statusRunningB: [String: Any] = [
        "Running": true,
        "Percent": 0.42,
        "DestinationMountPoint": "/Volumes/TMDriveB"
    ]
    let configuredBoth: [String: Any] = [
        "Destinations": [
            ["MountPoint": "/Volumes/TMDriveA", "ID": "ID-A"],
            ["MountPoint": "/Volumes/TMDriveB", "ID": "ID-B"],
        ]
    ]
    let sData = try! PropertyListSerialization.data(fromPropertyList: statusRunningB, format: .xml, options: 0)
    let dData = try! PropertyListSerialization.data(fromPropertyList: configuredBoth, format: .xml, options: 0)

    let stateA = parseTimeMachineState(statusPlist: sData, destinationInfoPlist: dData, volumePaths: ["/Volumes/TMDriveA"])
    check("TM active on B refuses stop offer for configured A", !stateA.canSafelyOfferStop && stateA.status == .runningOtherOrUnconfirmedTarget)

    let stateB = parseTimeMachineState(statusPlist: sData, destinationInfoPlist: dData, volumePaths: ["/Volumes/TMDriveB"])
    check("TM active on B confirms stop offer for B", stateB.canSafelyOfferStop && stateB.status == .runningConfirmedTarget)

    let failedProbe = parseTimeMachineState(statusPlist: nil, destinationInfoPlist: dData, volumePaths: ["/Volumes/TMDriveB"])
    checkEqual("TM probe failure returns .unknown (never .idle)", failedProbe.status, .unknown)

    let missingRunningPlist = try! PropertyListSerialization.data(fromPropertyList: ["Percent": 0.1], format: .xml, options: 0)
    let missingRunningState = parseTimeMachineState(statusPlist: missingRunningPlist, destinationInfoPlist: dData, volumePaths: ["/Volumes/TMDriveB"])
    checkEqual("TM plist missing Running key returns .unknown (never .idle)", missingRunningState.status, .unknown)
}

func testCLIParser() {
    checkEqual("no args -> gui", try? parseCLIArguments(["CastOff"]).get(), .gui)
    checkEqual("--help", try? parseCLIArguments(["CastOff", "--help"]).get(), .help)
    checkEqual("--version", try? parseCLIArguments(["CastOff", "--version"]).get(), .version)
    checkEqual("--list --json", try? parseCLIArguments(["CastOff", "--list", "--json"]).get(), .list(json: true))
    check("unknown flag fails", (try? parseCLIArguments(["CastOff", "--bogus"]).get()) == nil)
    check("--login missing arg fails", (try? parseCLIArguments(["CastOff", "--login"]).get()) == nil)
    check("--login invalid arg fails", (try? parseCLIArguments(["CastOff", "--login", "maybe"]).get()) == nil)
    check("--eject missing target fails", (try? parseCLIArguments(["CastOff", "--eject"]).get()) == nil)
    check("--list with --wait fails", (try? parseCLIArguments(["CastOff", "--list", "--wait"]).get()) == nil)
    check("--wait with --stop-cli fails", (try? parseCLIArguments(["CastOff", "--eject", "X", "--wait", "--stop-cli"]).get()) == nil)
    check("--wait with --quit-apps fails", (try? parseCLIArguments(["CastOff", "--eject", "X", "--wait", "--quit-apps"]).get()) == nil)
    check("--timeout without --wait fails", (try? parseCLIArguments(["CastOff", "--eject", "X", "--timeout", "10"]).get()) == nil)
    check("--wait with --dry-run fails", (try? parseCLIArguments(["CastOff", "--eject", "X", "--wait", "--dry-run"]).get()) == nil)
    check("--expect-identity missing value fails", (try? parseCLIArguments(["CastOff", "--eject", "disk4", "--expect-identity"]).get()) == nil)
    if case .success(.eject(let tgt, let tok, let ejectOnly, _, _, _, _)) = parseCLIArguments(["CastOff", "--eject", "disk4", "--eject-only", "--expect-identity", "attach:0x1"]) {
        check("--eject-only and --expect-identity parsed cleanly", tgt == "disk4" && tok == "attach:0x1" && ejectOnly)
    } else {
        check("--eject-only and --expect-identity parsed cleanly", false)
    }
    check("--eject-only with --wait fails", (try? parseCLIArguments(["CastOff", "--eject", "disk4", "--eject-only", "--wait"]).get()) == nil)
    check("--eject-only with --stop-cli fails", (try? parseCLIArguments(["CastOff", "--eject", "disk4", "--eject-only", "--stop-cli"]).get()) == nil)
    check("--eject-only without --expect-identity fails", (try? parseCLIArguments(["CastOff", "--eject", "disk4", "--eject-only"]).get()) == nil)
    checkEqual("LaunchServices -psn_ launches gui", try? parseCLIArguments(["CastOff", "-psn_0_12345"]).get(), .gui)
}

// MARK: - 2. Classification & Safety Policy Tests

func testClassificationAndSpoofRejection() {
    let realPath = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared"
    let readHandle = OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/a.txt")
    let writeHandle = OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .readWrite, path: "/Volumes/Backup/idx")
    let unknownHandle = OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .unknown, path: "/Volumes/Backup/idx")

    let realInfo = makeInfo(pid: 100, path: realPath, name: "mdworker_shared")
    let verified = classifyHolder(pid: 100, info: realInfo, fallbackName: "mdworker_shared", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("verified Apple mdworker_shared with read handle is auto-stoppable", verified.isAutoStoppable && verified.category == .appleStatelessIndexer)

    let emptyHandleIndexer = classifyHolder(pid: 100, info: realInfo, fallbackName: "mdworker_shared", fallbackUID: 501, handles: [], source: .dissenter, currentUID: 501)
    check("indexer with empty handles is NOT auto-stoppable", !emptyHandleIndexer.isAutoStoppable)

    let unknownModeIndexer = classifyHolder(pid: 100, info: realInfo, fallbackName: "mdworker_shared", fallbackUID: 501, handles: [unknownHandle], source: .lsof, currentUID: 501)
    check("indexer with unknown access mode is NOT auto-stoppable", !unknownModeIndexer.isAutoStoppable)

    let numberedNoneHandle = OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .none, path: "/Volumes/Backup/idx")
    let numberedNoneIndexer = classifyHolder(pid: 100, info: realInfo, fallbackName: "mdworker_shared", fallbackUID: 501, handles: [numberedNoneHandle], source: .lsof, currentUID: 501)
    check("numbered FD with blank access mode is NOT auto-stoppable", !numberedNoneIndexer.isAutoStoppable)

    let writingIndexer = classifyHolder(pid: 103, info: realInfo, fallbackName: "mdworker_shared", fallbackUID: 501, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("writing indexer is NOT auto-stoppable", !writingIndexer.isAutoStoppable)

    let spoofInfo = makeInfo(pid: 101, path: "/tmp/mdworker", name: "mdworker", appleSigned: false)
    let spoof = classifyHolder(pid: 101, info: spoofInfo, fallbackName: "mdworker", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("spoofed mdworker rejected from auto-stop", !spoof.isAutoStoppable && spoof.category == .cliProcess)

    let simInfo = makeInfo(pid: 102, path: "/private/var/run/com.apple.security.cryptexd/mnt/sim/System/Library/PrivateFrameworks/PhotoAnalysis.framework/Support/photoanalysisd", name: "photoanalysisd")
    let sim = classifyHolder(pid: 102, info: simInfo, fallbackName: "photoanalysisd", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("simulator runtime daemon rejected from auto-stop", !sim.isAutoStoppable)

    let accessoryApp = makeInfo(pid: 108, path: "/Applications/Dropbox.app/Contents/MacOS/Dropbox", name: "Dropbox", appleSigned: false, regularApp: false, quitEligible: true, appName: "Dropbox", bundleID: "com.getdropbox.dropbox")
    let db = classifyHolder(pid: 108, info: accessoryApp, fallbackName: "Dropbox", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("menu-bar app (Dropbox) classified as .guiApp for graceful Quit", db.category == .guiApp)

    let cwdHandle = OpenFileHandle(fdType: "cwd", fileType: "DIR", accessMode: .none, path: "/Volumes/Backup/proj")
    let shellUnderTerminal = LiveProcessInfo(
        pid: 106, uid: 501, ppid: 50, startTimeSec: 10, startTimeUsec: 0,
        executablePath: "/bin/zsh", processName: "zsh", isAppleSigned: true,
        runningAppName: nil, runningAppBundleID: nil, isRegularGUIApp: false, isQuitEligibleApp: false,
        owningAppPID: 50, owningAppName: "Terminal", owningAppBundleID: "com.apple.Terminal", owningAppInstanceID: nil
    )
    let shTerm = classifyHolder(pid: 106, info: shellUnderTerminal, fallbackName: "zsh", fallbackUID: 501, handles: [cwdHandle], source: .lsof, currentUID: 501)
    check("shell under Terminal is classified as .shell with cd ~ guidance", shTerm.category == .shell && shTerm.guidance.contains("cd ~"))

    let cp = classifyHolder(pid: 105, info: makeInfo(pid: 105, path: "/System/Library/PrivateFrameworks/CloudPhotoLibrary.framework/Support/cloudphotod", name: "cloudphotod"), fallbackName: "cloudphotod", fallbackUID: 501, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("user-owned Apple-signed cloudphotod classified as confirmable .appleAnalysisService (NOT auto-stoppable)",
          cp.category == .appleAnalysisService && !cp.isAutoStoppable)

    let cpRoot = classifyHolder(pid: 115, info: makeInfo(pid: 115, uid: 0, path: "/System/Library/PrivateFrameworks/CloudPhotoLibrary.framework/Support/cloudphotod", name: "cloudphotod"), fallbackName: "cloudphotod", fallbackUID: 0, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("root-owned cloudphotod stays protectedDaemon", cpRoot.category == .protectedDaemon)

    let fsev = classifyHolder(pid: 116, info: makeInfo(pid: 116, uid: 501, path: "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd", name: "fseventsd"), fallbackName: "fseventsd", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("fseventsd stays strictly protectedDaemon", fsev.category == .protectedDaemon)

    let mds = classifyHolder(pid: 924, info: makeInfo(pid: 924, uid: 308, path: "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores", name: "mds_stores"), fallbackName: "mds_stores", fallbackUID: nil, handles: [], source: .dissenter, currentUID: 501)
    check("mds_stores classified as spotlightDaemon", mds.category == .spotlightDaemon)
}

// MARK: - 3. Safety Invariants, Boundaries & Remediation Tests

func testStrongIdentityAndReplacementAtBoundaries() {
    let weakDrive = makeDrive(mediaUUID: nil, volUUID: nil, devicePath: nil, appearanceTime: nil)
    check("weak DriveIdentity fails hasStrongIdentity", !weakDrive.identity.hasStrongIdentity)

    // devicePath alone is reusable across unplug/replug on the same USB port and must fail hasStrongIdentity!
    let portOnlyDrive = makeDrive(mediaUUID: nil, volUUID: nil, devicePath: "IOService:/USB/Port1", appearanceTime: nil)
    check("devicePath-only DriveIdentity fails hasStrongIdentity", !portOnlyDrive.identity.hasStrongIdentity)

    let diskWeak = MockDiskBackend()
    diskWeak.drives = [weakDrive]
    let engineWeak = EjectEngine(disk: diskWeak, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
    if case .failed(.unsupportedTopology, _, _) = engineWeak.performEject(weakDrive) {
        check("weak identity fails closed (.unsupportedTopology, NEVER .disconnected) with zero OS mutations", diskWeak.unmountCalls.isEmpty && diskWeak.ejectCalls.isEmpty)
    } else {
        check("weak identity fails closed", false)
    }

    let original = makeDrive(bsd: "disk4", volName: "Untitled", volPath: "/Volumes/Untitled", mediaUUID: "UUID-OLD", volUUID: "V-OLD", devicePath: "IO:/1", appearanceTime: 100.0)
    let replacement = makeDrive(bsd: "disk4", volName: "Untitled", volPath: "/Volumes/Untitled", mediaUUID: "UUID-NEW", volUUID: "V-NEW", devicePath: "IO:/2", appearanceTime: 200.0)

    let diskBetween = MockDiskBackend()
    diskBetween.drives = [original]
    diskBetween.unmountResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    diskBetween.onUnmount = { _ in
        diskBetween.drives = [replacement]
    }
    let engineBetween = EjectEngine(disk: diskBetween, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
    if case .replaced = engineBetween.performEject(original) {
        check("replacement between unmount and eject aborts with zero eject calls", diskBetween.ejectCalls.isEmpty)
    } else {
        check("replacement between unmount and eject returns .replaced", false)
    }

    // Topology changes to multi-store BETWEEN unmount and eject (with volumes empty) -> refuses eject!
    let diskTopoChange = MockDiskBackend()
    let becomesMulti = Drive(id: original.id, identity: original.identity, volumes: [], mediaName: original.mediaName, protocolName: original.protocolName, topology: .multiStore)
    diskTopoChange.drives = [original]
    diskTopoChange.unmountResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    diskTopoChange.onUnmount = { _ in
        diskTopoChange.drives = [becomesMulti]
    }
    let topoOut = EjectEngine(disk: diskTopoChange, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(original)
    if case .failed(.unsupportedTopology, _, _) = topoOut {
        check("multi-store detected before eject refuses ejectWholeDisk (and does NOT falsely report exit 4)", diskTopoChange.ejectCalls.isEmpty)
    } else {
        check("multi-store detected before eject refuses ejectWholeDisk", false, "got \(topoOut)")
    }

    // Sol Round 8 Non-blocking #1: if a volume remounts during failed physical eject, return `.failed`, NOT `.unmountedButEjectFailed`!
    let diskRemountOnEject = MockDiskBackend()
    diskRemountOnEject.drives = [original]
    diskRemountOnEject.unmountResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    diskRemountOnEject.ejectResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "eject busy", dissenter: nil)]
    diskRemountOnEject.onEject = { _ in
        // Simulate volume remounting during failed physical eject!
        diskRemountOnEject.drives = [original]
    }
    let remountOut = EjectEngine(disk: diskRemountOnEject, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(original)
    if case .blocked(.busy, _, _) = remountOut {
        check("volume remounting during failed physical eject does NOT return .unmountedButEjectFailed", true)
    } else {
        check("volume remounting during failed physical eject does NOT return .unmountedButEjectFailed", false, "got \(remountOut)")
    }
}

func testRound4RegressionGuards() {
    let drive = makeDrive()

    // 1. Opus #1: labeled `break retryLoop` stops immediately on permanent `.ioError` (1 unmount call, NOT 3!)
    let diskRetry = MockDiskBackend()
    diskRetry.drives = [drive]
    diskRetry.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .ioError, details: "I/O error", dissenter: nil),
        DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil),
    ]
    let outRetry = EjectEngine(disk: diskRetry, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
        .remediateAndEject(drive, actions: [])
    if case .failed(.ioError, _, _) = outRetry {
        checkEqual("bounded retry breaks immediately on permanent .ioError (1 unmount call)", diskRetry.unmountCalls.count, 1)
    } else {
        check("bounded retry stops on .ioError", false, "got \(outRetry)")
    }

    // 2. Opus suggestion: hdiutil failure downgrades dry-run completeness to .dryRunUncertain
    let inspHdiFail = MockProcessInspector()
    inspHdiFail.nestedImagesComplete = false
    var dryOpts = EjectOptions()
    dryOpts.dryRun = true
    let diskDry = MockDiskBackend()
    diskDry.drives = [drive]
    let outDry = EjectEngine(disk: diskDry, inspector: inspHdiFail, controller: MockProcessController(), clock: FakeClock())
        .performEject(drive, options: dryOpts)
    if case .dryRunUncertain = outDry {
        check("hdiutil failure downgrades dry-run to .dryRunUncertain", true)
    } else {
        check("hdiutil failure downgrades dry-run to .dryRunUncertain", false, "got \(outDry)")
    }

    // 3. Sol #8: unidentified nested image (attachedIdentity == nil) is NOT offered and rejected by remediateAndEject
    let unidentifiedImg = NestedDiskImage(imagePath: "/Volumes/Backup/x.dmg", attachedWholeDiskBSD: "disk9", attachedIdentity: nil, mountPoints: ["/Volumes/X"])
    let inspNested = MockProcessInspector()
    inspNested.nestedImages = [unidentifiedImg]
    let engNested = EjectEngine(disk: diskDry, inspector: inspNested, controller: MockProcessController(), clock: FakeClock())
    let rem = engNested.buildRemediation(from: engNested.inspect(drive))
    check("unidentified nested image is excluded from remediation offers", rem.nestedDiskImages.isEmpty)

    let diskNested = MockDiskBackend()
    diskNested.drives = [drive]
    diskNested.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
    ]
    let nestedOut = EjectEngine(disk: diskNested, inspector: inspNested, controller: MockProcessController(), clock: FakeClock())
        .remediateAndEject(drive, actions: [.ejectNestedImages(images: [unidentifiedImg])])
    if case .blocked(_, _, let rep) = nestedOut {
        check("remediateAndEject refuses unidentified nested image without ejecting it", rep.nestedImagesEjected.isEmpty && !diskNested.unmountCalls.contains("disk9"))
    } else {
        check("remediateAndEject refuses unidentified nested image", false, "got \(nestedOut)")
    }

    // 4. Sol #7: CLI performEject --close-finder refuses when fresh scan is incomplete (cannot rule out Finder copy)
    let diskFinder = MockDiskBackend()
    diskFinder.drives = [drive]
    diskFinder.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil)]
    let inspFinder = MockProcessInspector()
    var fScan = 0
    inspFinder.scanHandler = {
        fScan += 1
        if fScan == 1 {
            return LsofScanResult(processes: [RawLsofProcess(pid: 300, command: "Finder", uid: 501, handles: [
                OpenFileHandle(fdType: "3", fileType: "DIR", accessMode: .read, path: "/Volumes/Backup")
            ])], completeness: .completeForCurrentUser, diagnostics: [])
        }
        return LsofScanResult(processes: [], completeness: .partial, diagnostics: ["lsof timed out"])
    }
    inspFinder.processInfoByPID[300] = makeInfo(pid: 300, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", name: "Finder", regularApp: true, appName: "Finder", bundleID: "com.apple.finder")
    let ctrlFinder = MockProcessController()
    var cliFinderOpts = EjectOptions()
    cliFinderOpts.closeFinderWindows = true
    _ = EjectEngine(disk: diskFinder, inspector: inspFinder, controller: ctrlFinder, clock: FakeClock()).performEject(drive, options: cliFinderOpts)
    check("CLI --close-finder refuses when fresh copy-check scan is incomplete", !ctrlFinder.finderClosedCalled)

    // 5. Completed unmount error that left volumes unmounted proceeds to eject and reports .unmountedButEjectFailed
    let diskUnmounted = MockDiskBackend()
    let emptyVolDrive = Drive(id: drive.id, identity: drive.identity, volumes: [], mediaName: drive.mediaName, protocolName: drive.protocolName, topology: .singleStore)
    diskUnmounted.drives = [drive]
    diskUnmounted.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .unknown, details: "completed error", dissenter: nil, callbackPending: false)]
    diskUnmounted.onUnmount = { _ in
        diskUnmounted.drives = [emptyVolDrive]
    }
    diskUnmounted.ejectResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "eject busy", dissenter: nil)]
    let strandedOut = EjectEngine(disk: diskUnmounted, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(drive)
    if case .unmountedButEjectFailed = strandedOut {
        check("completed unmount error that left volumes unmounted proceeds to eject and reports .unmountedButEjectFailed", diskUnmounted.ejectCalls == ["disk4"])
    } else {
        check("completed unmount error leaving volumes unmounted never strands user", false, "got \(strandedOut)")
    }

    // 5b. Sol Round 11 Blocking #1: Pending unmount timeout (`callbackPending: true`) MUST STOP
    // before phase two with ZERO ejectWholeDisk calls even when inventory looks empty!
    let diskPendingTimeout = MockDiskBackend()
    diskPendingTimeout.drives = [drive]
    diskPendingTimeout.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .timedOut, details: "DA unmount pending", dissenter: nil, callbackPending: true)]
    diskPendingTimeout.onUnmount = { _ in
        diskPendingTimeout.drives = [emptyVolDrive]
    }
    let pendingOut = EjectEngine(disk: diskPendingTimeout, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(drive)
    if case .failed(.timedOut, _, _) = pendingOut {
        check("pending unmount timeout stops before phase two with zero eject calls even when volumes look empty", diskPendingTimeout.ejectCalls.isEmpty)
    } else {
        check("pending unmount timeout stops before phase two", false, "got \(pendingOut)")
    }

    // 5c. Sol Round 11 & 12 Blocking #1, #2, #3 + Opus Blocking #1:
    // Real DASession + real DispatchQueue serialized teardown, BOTH callback orders (operation first
    // AND same-batch double completion), cross-process flock contention while pending, unbounded wait
    // until background completion, and clean lock release AFTER serialized queue teardown!
    let tmpLockDir = FileManager.default.temporaryDirectory.appendingPathComponent("castoff-locktest-\(getpid())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tmpLockDir) }
    let liveBackend1 = LiveDiskBackend(lockDir: tmpLockDir)
    let liveBackend2 = LiveDiskBackend(lockDir: tmpLockDir)
    let lockDrive = makeDrive(bsd: "disk99", mediaUUID: "LOCK-TEST-UUID", appearanceTime: 500.0)
    if let originalLock = liveBackend1.acquireLock(for: lockDrive),
       let realSession = DASessionCreate(kCFAllocatorDefault)
    {
        let realQueue = DispatchQueue(label: "test.da.teardown")
        DASessionSetDispatchQueue(realSession, realQueue)
        let lateBox = DACallbackBox()
        liveBackend1.retainPendingTimeout(for: lockDrive, box: lateBox, session: realSession, queue: realQueue, callerLock: originalLock)
        // Caller's defer releases originalLock; ownership was transferred with ZERO unlock gap!
        originalLock.release()

        check("pending timeout is reported as unresolved", liveBackend1.hasUnresolvedTimedOutRequests() && liveBackend1.isDiskPendingTimeout(lockDrive))
        check("same backend refuses overlapping lock while timeout is pending", liveBackend1.acquireLock(for: lockDrive) == nil)
        check("second independent backend/process is blocked by transferred per-disk flock while pending", liveBackend2.acquireLock(for: lockDrive) == nil)
        check("short wait returns false while request remains pending", !liveBackend1.waitForUnresolvedTimedOutRequests(timeout: 0.15))

        let notifySem = DispatchSemaphore(value: 0)
        liveBackend1.onPendingTimeoutResolved = { notifySem.signal() }

        // Pause the DA queue batch AFTER `markCompleted()` runs, to prove `unresolvedTimedOutDisks`
        // stays unresolved and locks stay held until AFTER serialized queue teardown finishes!
        let enteredBatch = DispatchSemaphore(value: 0)
        let releaseBatch = DispatchSemaphore(value: 0)
        realQueue.async {
            lateBox.markCompleted() // First callback in batch
            lateBox.markCompleted() // Second callback in same batch (safe no-op!)
            enteredBatch.signal()
            _ = releaseBatch.wait(timeout: .now() + 5.0)
        }
        _ = enteredBatch.wait(timeout: .now() + 5.0)

        check("entry stays unresolved while DA callback batch is still running before queued teardown",
              liveBackend1.hasUnresolvedTimedOutRequests()
                && !liveBackend1.waitForUnresolvedTimedOutRequests(timeout: 0.1)
                && liveBackend2.acquireLock(for: lockDrive) == nil)

        // Now let the batch finish so queued serialized teardown executes!
        releaseBatch.signal()
        let waitedOK = liveBackend1.waitForUnresolvedTimedOutRequests(timeout: nil)

        // NO extra realQueue.sync needed: wait returning true proves teardown & unlock ALREADY ran!
        check("unbounded wait resolves ONLY after serialized teardown finishes",
              waitedOK && !liveBackend1.hasUnresolvedTimedOutRequests() && !liveBackend1.isDiskPendingTimeout(lockDrive))
        if let afterLock = liveBackend2.acquireLock(for: lockDrive) {
            check("second backend/process acquires per-disk lock immediately once wait returns", true)
            afterLock.release()
        } else {
            check("second backend/process acquires per-disk lock immediately once wait returns", false)
        }
        check("observer callback fires cleanly after teardown", notifySem.wait(timeout: .now() + 2.0) == .success)
    } else {
        check("LiveDiskBackend acquires initial test lock and DASession", false)
    }

    // 5d. Sol Round 14 Blocking #1: Real NSAppleEventDescriptor kAEQuitReason parameter extraction!
    let aevtClass: AEEventClass = 0x6165_7674 // 'aevt' kCoreEventClass
    let quitID: AEEventID = 0x7175_6974       // 'quit' kAEQuitApplication
    let logoutEvent = NSAppleEventDescriptor.appleEvent(
        withEventClass: aevtClass, eventID: quitID, targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    logoutEvent.setParam(NSAppleEventDescriptor(typeCode: 0x6C6F_676F), forKeyword: QuitGuardPolicy.quitReasonKeyword)
    check("real NSAppleEventDescriptor with kAELogOut parameter allows system termination",
          QuitGuardPolicy.isSystemLogoutOrShutdown(event: logoutEvent))

    let shutdownEvent = NSAppleEventDescriptor.appleEvent(
        withEventClass: aevtClass, eventID: quitID, targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    shutdownEvent.setParam(NSAppleEventDescriptor(typeCode: 0x7368_7574), forKeyword: QuitGuardPolicy.quitReasonKeyword)
    check("real NSAppleEventDescriptor with kAEShutDown parameter allows system termination",
          QuitGuardPolicy.isSystemLogoutOrShutdown(event: shutdownEvent))

    let attrLogoutEvent = NSAppleEventDescriptor.appleEvent(
        withEventClass: aevtClass, eventID: quitID, targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    attrLogoutEvent.setAttribute(NSAppleEventDescriptor(typeCode: 0x6C6F_676F), forKeyword: QuitGuardPolicy.quitReasonKeyword)
    check("real NSAppleEventDescriptor with kAELogOut attribute ALSO allows system termination",
          QuitGuardPolicy.isSystemLogoutOrShutdown(event: attrLogoutEvent))

    let manualQuitEvent = NSAppleEventDescriptor.appleEvent(
        withEventClass: aevtClass, eventID: quitID, targetDescriptor: nil,
        returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
    )
    check("real NSAppleEventDescriptor for manual Quit (no kAEQuitReason param) NEVER bypasses Quit guard",
          !QuitGuardPolicy.isSystemLogoutOrShutdown(event: manualQuitEvent))
    check("nil currentAppleEvent NEVER bypasses Quit guard",
          !QuitGuardPolicy.isSystemLogoutOrShutdown(event: nil))

    // 5e. Sol Round 13 & 14 Blocking #2 & #3: performPhysicalEjectOnly enforces BOTH eject-only AND exact attachment!
    let diskRetryRemounted = MockDiskBackend()
    diskRetryRemounted.drives = [drive]
    let ctrlRetryRemounted = MockProcessController()
    let retryRemountOut = EjectEngine(disk: diskRetryRemounted, inspector: MockProcessInspector(), controller: ctrlRetryRemounted, clock: FakeClock())
        .performPhysicalEjectOnly(emptyVolDrive)
    if case .failed(.busy, _, _) = retryRemountOut {
        check("performPhysicalEjectOnly refuses remounted drive with zero unmount/eject/stop calls",
              diskRetryRemounted.unmountCalls.isEmpty && diskRetryRemounted.ejectCalls.isEmpty && ctrlRetryRemounted.terminatedPIDs.isEmpty)
    } else {
        check("performPhysicalEjectOnly refuses remounted drive", false, "got \(retryRemountOut)")
    }

    // Missing live appearanceTime (same mediaUUID!) MUST be rejected by performPhysicalEjectOnly!
    let missingTSDrive = Drive(
        id: emptyVolDrive.id,
        identity: DriveIdentity(bsdName: emptyVolDrive.id, devicePath: emptyVolDrive.identity.devicePath, mediaUUID: emptyVolDrive.identity.mediaUUID, appearanceTime: nil, volumeUUIDs: []),
        volumes: [], mediaName: emptyVolDrive.mediaName, protocolName: emptyVolDrive.protocolName, topology: .singleStore
    )
    let diskMissingTS = MockDiskBackend()
    diskMissingTS.drives = [missingTSDrive]
    let missingTSOut = EjectEngine(disk: diskMissingTS, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
        .performPhysicalEjectOnly(emptyVolDrive)
    if case .failed(.unsupportedTopology, _, _) = missingTSOut {
        check("performPhysicalEjectOnly refuses missing live appearanceTime (.unsupportedTopology, NEVER .replaced, zero disk calls)",
              diskMissingTS.unmountCalls.isEmpty && diskMissingTS.ejectCalls.isEmpty)
    } else {
        check("performPhysicalEjectOnly refuses missing live appearanceTime", false, "got \(missingTSOut)")
    }

    let diskRetryEmpty = MockDiskBackend()
    diskRetryEmpty.drives = [emptyVolDrive]
    let retryEmptyOut = EjectEngine(disk: diskRetryEmpty, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
        .performPhysicalEjectOnly(emptyVolDrive)
    if case .ejected = retryEmptyOut {
        check("performPhysicalEjectOnly ejects verified empty disk with zero unmount calls",
              diskRetryEmpty.unmountCalls.isEmpty && diskRetryEmpty.ejectCalls == ["disk4"])
    } else {
        check("performPhysicalEjectOnly ejects verified empty disk", false, "got \(retryEmptyOut)")
    }

    // 6. Sol #2: unknown topology fails closed!
    let unknownTopoDrive = makeDrive(topology: .unknown)
    let diskUnknown = MockDiskBackend()
    diskUnknown.drives = [unknownTopoDrive]
    let unknownOut = EjectEngine(disk: diskUnknown, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(unknownTopoDrive)
    if case .failed(.unsupportedTopology, _, _) = unknownOut {
        check("unknown topology fails closed with zero OS mutations", diskUnknown.unmountCalls.isEmpty)
    } else {
        check("unknown topology fails closed", false, "got \(unknownOut)")
    }

    // 7. Sol Non-blocking #2: Finder holding a WRITE handle vetoes closeFinderWindows!
    let diskFinderWrite = MockDiskBackend()
    diskFinderWrite.drives = [drive]
    diskFinderWrite.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil)]
    let inspFinderWrite = MockProcessInspector()
    inspFinderWrite.scanHandler = {
        LsofScanResult(processes: [RawLsofProcess(pid: 301, command: "Finder", uid: 501, handles: [
            OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .write, path: "/Volumes/Backup/out.tmp")
        ])], completeness: .completeForCurrentUser, diagnostics: [])
    }
    inspFinderWrite.processInfoByPID[301] = makeInfo(pid: 301, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", name: "Finder", regularApp: true, appName: "Finder", bundleID: "com.apple.finder")
    let ctrlFinderWrite = MockProcessController()
    var finderWriteOpts = EjectOptions()
    finderWriteOpts.closeFinderWindows = true
    _ = EjectEngine(disk: diskFinderWrite, inspector: inspFinderWrite, controller: ctrlFinderWrite, clock: FakeClock()).performEject(drive, options: finderWriteOpts)
    check("Finder write handle vetoes closeFinderWindows", !ctrlFinderWrite.finderClosedCalled)

    // 8. Opus #4: Spotlight Settings shortcut is FALSE on idle Inspect, TRUE only when busy with 0 visible holders!
    let engSpot = EjectEngine(disk: diskDry, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
    let inspSpot = engSpot.inspect(drive)
    check("idle Inspect does NOT enable Spotlight Settings shortcut", !engSpot.buildRemediation(from: inspSpot, isBusyResult: false).openSpotlightSettings)
    check("busy with 0 visible holders enables Spotlight Settings shortcut", engSpot.buildRemediation(from: inspSpot, isBusyResult: true).openSpotlightSettings)

    // 9. Sol #2 (Round 6) + Round 7: lossless exact appearanceTime bit-match + strict attachment propagation!
    if let tok = drive.identity.retryToken {
        check("retryToken matches exact same attachment", drive.identity.matchesRetryToken(tok))
        check("retryToken rejects mismatched UUID", !drive.identity.matchesRetryToken("attach:0x4059000000000000,media:WRONG-UUID"))
        // Same mediaUUID + same devicePath, but DIFFERENT appearanceTime (even <10ms!) MUST be rejected!
        let sub10ms = makeDrive(mediaUUID: "MEDIA-UUID-1", volUUID: "VOL-UUID-1", devicePath: "IOService:/USB/MEDIA-UUID-1", appearanceTime: 100.005)
        check("retryToken rejects same UUID with <10ms different appearanceTime", !sub10ms.identity.matchesRetryToken(tok))
        check("DriveIdentity.matches rejects <10ms different appearanceTime", !drive.identity.matches(sub10ms.identity))
    } else {
        check("strong DriveIdentity with appearanceTime produces a retryToken", false)
    }
    let noAppearance = makeDrive(mediaUUID: "MEDIA-UUID-1", volUUID: "VOL-UUID-1", appearanceTime: nil)
    check("DriveIdentity without appearanceTime refuses to emit retryToken", noAppearance.identity.retryToken == nil)
    // Strict attachment mode refuses fallback to mediaUUID when live appearanceTime is missing!
    let strictOrig = drive.identity.requiringExactAttachment()
    check("strict retry identity rejects missing live appearanceTime even when mediaUUID matches", !strictOrig.matches(noAppearance.identity))
    // Opus Round 7 #2: same mediaUUID + same appearanceTime with different mounted volumeUUIDs is NOT a replacement!
    let otherVolSameDisk = makeDrive(mediaUUID: "MEDIA-UUID-1", volUUID: "VOL-UUID-DIFFERENT", devicePath: "IOService:/USB/MEDIA-UUID-1", appearanceTime: 100.0)
    check("same mediaUUID + appearanceTime with different mounted partition is still same attachment", drive.identity.matches(otherVolSameDisk.identity))

    // 9b. Sol Round 7 Blocking #1: Darwin getmntinfo_r_np returning 0 fails closed, and unresolved sibling fails closed!
    check("Darwin getmntinfo_r_np returning 0 is treated as error (fail closed)", !interpretMountTableCount(0))
    check("Darwin getmntinfo_r_np returning >0 is valid", interpretMountTableCount(3))
    let partialSnap = ExternalDriveSnapshot(drives: [drive], unresolvedMountBSDs: ["disk4"], hasUnresolvedDiskMount: true)
    check("snapshot with unresolved disk mount flags target as unresolved", partialSnap.isUnresolved(forPhysicalBSD: "disk4"))

    // 10. Sol #1 (Round 6) + Sol Round 8 Blocking #3 & Non-blocking #3:
    // If a volume is STILL mounted after unmount returns success (osReportedBusy == false):
    //   - refuse physical eject
    //   - perform ZERO controller calls (no auto-stop indexer SIGTERM and no --stop-cli!)
    //   - do NOT enable Spotlight Settings hint
    let diskStillMounted = MockDiskBackend()
    diskStillMounted.autoClearVolumesOnUnmount = false
    diskStillMounted.drives = [drive]
    diskStillMounted.unmountResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    let inspStillMounted = MockProcessInspector()
    let mdPathStill = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared"
    inspStillMounted.scanHandler = {
        LsofScanResult(processes: [RawLsofProcess(pid: 910, command: "mdworker_shared", uid: 501, handles: [
            OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/x")
        ])], completeness: .completeForCurrentUser, diagnostics: [])
    }
    inspStillMounted.processInfoByPID[910] = makeInfo(pid: 910, path: mdPathStill, name: "mdworker_shared", startSec: 1)
    let ctrlStillMounted = MockProcessController()
    var activeOpts = EjectOptions()
    activeOpts.stopCLIProcesses = true
    let stillMountedOut = EjectEngine(disk: diskStillMounted, inspector: inspStillMounted, controller: ctrlStillMounted, clock: FakeClock()).performEject(drive, options: activeOpts)
    if case .blocked(.busy, _, let repStill) = stillMountedOut {
        check("non-empty inventory after unmount refuses physical eject, sets osReportedBusy=false, omits interactive remediation, and performs zero controller calls",
              diskStillMounted.ejectCalls.isEmpty
                && ctrlStillMounted.terminatedPIDs.isEmpty
                && ctrlStillMounted.quitAppPIDs.isEmpty
                && !repStill.osReportedBusy
                && repStill.availableRemediation == nil)
    } else {
        check("non-empty inventory after unmount refuses physical eject without signaling", false, "got \(stillMountedOut)")
    }

    // 10b. Sol Round 9 Non-blocking #2: Nested image per-disk lock contention produces ZERO inner-disk OS calls!
    let innerDrive = makeDrive(bsd: "disk9", volName: "Inner", volPath: "/Volumes/Inner", mediaUUID: "INNER-UUID", volUUID: "IV1", devicePath: "IO:/inner", appearanceTime: 150.0)
    let lockedInnerImg = NestedDiskImage(imagePath: "/Volumes/Backup/inner.dmg", attachedWholeDiskBSD: "disk9", attachedIdentity: innerDrive.identity, mountPoints: ["/Volumes/Inner"])
    let diskInnerLock = MockDiskBackend()
    diskInnerLock.drives = [drive, innerDrive]
    diskInnerLock.deniedLockIDs = ["disk9"]
    diskInnerLock.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
    ]
    let inspInnerLock = MockProcessInspector()
    inspInnerLock.nestedImages = [lockedInnerImg]
    let innerLockOut = EjectEngine(disk: diskInnerLock, inspector: inspInnerLock, controller: MockProcessController(), clock: FakeClock())
        .remediateAndEject(drive, actions: [.ejectNestedImages(images: [lockedInnerImg])])
    if case .blocked(_, _, let repInner) = innerLockOut {
        check("nested image lock contention produces zero inner-disk unmount/eject calls",
              !diskInnerLock.unmountCalls.contains("disk9") && !diskInnerLock.ejectCalls.contains("disk9") && repInner.nestedImagesEjected.isEmpty)
    } else {
        check("nested image lock contention skips inner disk cleanly", false, "got \(innerLockOut)")
    }

    // 10b2. Sol Round 15 Blocking #2: Nested disk image timeout pauses outer workflow and carries inner attachment!
    let diskInnerTimeout = MockDiskBackend()
    diskInnerTimeout.drives = [drive, innerDrive]
    diskInnerTimeout.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "outer busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .timedOut, details: "inner timed out", dissenter: nil, callbackPending: true),
    ]
    let ctrlInnerTimeout = MockProcessController()
    let innerTimeoutOut = EjectEngine(disk: diskInnerTimeout, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
        .remediateAndEject(drive, actions: [
            .ejectNestedImages(images: [lockedInnerImg]),
            .closeFinderWindows
        ])
    if case .failed(.timedOut, _, let repInnerTO) = innerTimeoutOut {
        check("nested image timeout pauses outer workflow and carries exact inner Drive (isDiskImage + nestedParentDriveName + hadPendingTimeout)",
              repInnerTO.hadPendingTimeout
                && repInnerTO.pendingRecoveryDrive?.id == "disk9"
                && repInnerTO.pendingRecoveryDrive?.isDiskImage == true
                && repInnerTO.pendingRecoveryDrive?.nestedParentDriveName == "Backup"
                && repInnerTO.pendingRecoveryDrive?.identity.retryToken == innerDrive.identity.retryToken
                && !ctrlInnerTimeout.finderClosedCalled
                && diskInnerTimeout.unmountCalls == ["disk4", "disk9"])

        // Reconcile after late teardown already finished leaving inner disk unmounted -> upgrades to exit 4 targeting inner disk!
        let unmountedInner = Drive(
            id: innerDrive.id, identity: innerDrive.identity, volumes: [],
            mediaName: "inner.dmg", protocolName: "Disk Image", topology: .singleStore,
            mediaKind: .diskImage, nestedParentDriveName: "Backup"
        )
        diskInnerTimeout.drives = [drive, unmountedInner]
        let reconciledInner = EjectEngine(disk: diskInnerTimeout, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        if case .unmountedButEjectFailed(_, let recMsg, let repRec) = reconciledInner {
            check("post-teardown reconciliation upgrades already-finished nested timeout to exit 4 targeting inner disk",
                  repRec.pendingRecoveryDrive?.id == "disk9"
                    && repRec.pendingRecoveryDrive?.mediaKind == .diskImage
                    && repRec.pendingRecoveryDrive?.nestedParentDriveName == "Backup"
                    && recMsg.contains("Outer drive Backup was not ejected"))
        } else {
            check("post-teardown reconciliation upgrades already-finished nested timeout to exit 4", false, "got \(reconciledInner)")
        }

        // Sol Round 17 Blocking #1: ALL other settled states (.disconnected, .replaced, still-mounted, .unknown)
        let diskDisc = MockDiskBackend()
        diskDisc.attachmentHandler = { _ in .disconnected }
        let recDisc = EjectEngine(disk: diskDisc, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        if case .disconnected(let repDisc) = recDisc {
            check("post-teardown reconciliation maps confirmed detach to .disconnected (exit 3) naming inner + outer",
                  recDisc.exitCode == .disconnected
                    && (repDisc.notes.last?.contains("finished") ?? false)
                    && (repDisc.notes.last?.contains("Outer drive Backup was not ejected") ?? false))
        } else {
            check("post-teardown reconciliation maps confirmed detach to .disconnected", false, "got \(recDisc)")
        }

        let diskRepl = MockDiskBackend()
        diskRepl.attachmentHandler = { _ in .replaced(drive) }
        let recRepl = EjectEngine(disk: diskRepl, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        check("post-teardown reconciliation maps replacement to .replaced (exit 3)", recRepl.exitCode == .disconnected)

        let diskMounted = MockDiskBackend()
        diskMounted.attachmentHandler = { orig in .present(orig.with(volumes: innerDrive.volumes, topology: .singleStore)) }
        let recMounted = EjectEngine(disk: diskMounted, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        if case .failed(.timedOut, let mMsg, _) = recMounted {
            check("post-teardown reconciliation on still-mounted disk reports request finished (NOT still pending)",
                  mMsg.contains("finished") && mMsg.contains("still mounted") && !mMsg.contains("still pending"))
        } else {
            check("post-teardown reconciliation on still-mounted disk", false, "got \(recMounted)")
        }

        let diskUnk = MockDiskBackend()
        diskUnk.attachmentHandler = { orig in .present(orig.with(topology: .unknown)) }
        let recUnk = EjectEngine(disk: diskUnk, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        if case .failed(.timedOut, let uMsg, _) = recUnk {
            check("post-teardown reconciliation on .unknown topology reports finished + could not be verified",
                  uMsg.contains("finished") && uMsg.contains("could not be verified"))
        } else {
            check("post-teardown reconciliation on .unknown topology", false, "got \(recUnk)")
        }

        // Sol Round 18 Non-Blocking #2 & Opus Non-Blocking #2: unmounted .multiStore MUST NOT say "still mounted"!
        let diskMultiUnmounted = MockDiskBackend()
        diskMultiUnmounted.attachmentHandler = { orig in .present(orig.with(volumes: [], topology: .multiStore)) }
        let recMultiUnmounted = EjectEngine(disk: diskMultiUnmounted, inspector: inspInnerLock, controller: ctrlInnerTimeout, clock: FakeClock())
            .reconcilePendingTimeoutOutcome(innerTimeoutOut, originalDrive: drive)
        if case .failed(.timedOut, let msMsg, _) = recMultiUnmounted {
            check("post-teardown reconciliation on unmounted .multiStore reports unmounted multi-store (NEVER still mounted)",
                  msMsg.contains("unmounted") && msMsg.contains("multi-store") && !msMsg.contains("still mounted"))
        } else {
            check("post-teardown reconciliation on unmounted .multiStore", false, "got \(recMultiUnmounted)")
        }

        // Sol Round 18 Blocking #1: missing identity evidence (no appearanceTime on original OR live)
        // MUST report inconclusive (NOT .disconnected or .replaced)!
        let uuidOnlyIdentity = DriveIdentity(bsdName: "disk14", devicePath: nil, mediaUUID: "UUID-ONLY-14", appearanceTime: nil, volumeUUIDs: [])
        let uuidOnlyDrive = Drive(id: "disk14", identity: uuidOnlyIdentity, volumes: [], mediaName: "NoTS", protocolName: "USB", topology: .singleStore)
        let uuidOnlyTimeout = EjectOutcome.failed(.timedOut, "still pending", EjectReport(
            drive: uuidOnlyDrive, stopAttempts: [], nestedImagesEjected: [],
            timeMachineStopped: false, finderWindowsClosed: false,
            osReportedBusy: false, hadPendingTimeout: true, pendingRecoveryDrive: nil,
            inspection: nil, availableRemediation: nil, notes: []
        ))
        let recMissingOrigTS = EjectEngine(disk: LiveDiskBackend(), inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
            .reconcilePendingTimeoutOutcome(uuidOnlyTimeout, originalDrive: uuidOnlyDrive)
        if case .failed(.timedOut, let noTsMsg, _) = recMissingOrigTS {
            check("reconcilePendingTimeoutOutcome with missing original appearanceTime returns inconclusive (NEVER .disconnected)",
                  noTsMsg.contains("could not be verified") && recMissingOrigTS.exitCode == .failed)
        } else {
            check("reconcilePendingTimeoutOutcome with missing original appearanceTime", false, "got \(recMissingOrigTS)")
        }
        // LiveDiskBackend.verifyAttachment with strict identity lacking appearanceTime -> .present(.unknown), NEVER .disconnected!
        if case .present(let liveWeak) = LiveDiskBackend().verifyAttachment(for: uuidOnlyDrive.with(identity: uuidOnlyIdentity.requiringExactAttachment())) {
            check("LiveDiskBackend.verifyAttachment with missing strict appearanceTime returns inconclusive .present(.unknown)", liveWeak.topology == .unknown)
        } else {
            check("LiveDiskBackend.verifyAttachment with missing strict appearanceTime", false)
        }
        // Missing live appearanceTime with matching mediaUUID -> NOT contradictory, returns inconclusive (NEVER .replaced)!
        let strictWithTS = DriveIdentity(bsdName: "disk14", devicePath: nil, mediaUUID: "UUID-ONLY-14", appearanceTime: 100.0, volumeUUIDs: [], requireExactAttachment: true)
        check("matching mediaUUID with missing live appearanceTime is NOT a contradictory anchor", !strictWithTS.hasContradictoryAnchor(with: uuidOnlyIdentity))
        let diffMediaUUID = DriveIdentity(bsdName: "disk14", devicePath: nil, mediaUUID: "UUID-DIFF-99", appearanceTime: nil, volumeUUIDs: [])
        check("different mediaUUID IS a contradictory anchor", strictWithTS.hasContradictoryAnchor(with: diffMediaUUID))
        let diskMissingLiveTS = MockDiskBackend()
        diskMissingLiveTS.drives = [uuidOnlyDrive]
        let origStrictDrive = Drive(id: "disk14", identity: strictWithTS, volumes: [], mediaName: "StrictWithTS", protocolName: "USB", topology: .singleStore)
        let strictTimeout = EjectOutcome.failed(.timedOut, "still pending", EjectReport(
            drive: origStrictDrive, stopAttempts: [], nestedImagesEjected: [],
            timeMachineStopped: false, finderWindowsClosed: false,
            osReportedBusy: false, hadPendingTimeout: true, pendingRecoveryDrive: nil,
            inspection: nil, availableRemediation: nil, notes: []
        ))
        let recMissingLiveTS = EjectEngine(disk: diskMissingLiveTS, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
            .reconcilePendingTimeoutOutcome(strictTimeout, originalDrive: origStrictDrive)
        if case .failed(.timedOut, let liveTsMsg, _) = recMissingLiveTS {
            check("reconcilePendingTimeoutOutcome with missing live appearanceTime & matching mediaUUID returns inconclusive (NEVER .replaced)",
                  liveTsMsg.contains("could not be verified") && recMissingLiveTS.exitCode == .failed)
        } else {
            check("reconcilePendingTimeoutOutcome with missing live appearanceTime", false, "got \(recMissingLiveTS)")
        }

        // Opus Round 17 Blocking #1: performPhysicalEjectOnly preserves nestedParentDriveName & mediaKind
        // through a realistic verifyAttachment that copies metadata from `original`!
        let diskRetryNested = MockDiskBackend()
        diskRetryNested.attachmentHandler = { orig in
            .present(orig.with(volumes: [], topology: .singleStore))
        }
        diskRetryNested.ejectResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
        let retryNestedOut = EjectEngine(disk: diskRetryNested, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
            .performPhysicalEjectOnly(unmountedInner)
        if case .ejected(let repNestedOK) = retryNestedOut {
            check("performPhysicalEjectOnly preserves nestedParentDriveName and mediaKind=.diskImage on success",
                  repNestedOK.drive.mediaKind == .diskImage && repNestedOK.drive.nestedParentDriveName == "Backup")
        } else {
            check("performPhysicalEjectOnly preserves nestedParentDriveName", false, "got \(retryNestedOut)")
        }
    } else {
        check("nested image timeout propagates typed .failed(.timedOut) carrying inner attachment", false, "got \(innerTimeoutOut)")
    }

    // 10b3. Sol Round 16 Blocking #1: cancellation during bounded retry MUST NOT overwrite a pending DA timeout!
    var cancelDuringRetry = false
    let diskCancelTimeout = MockDiskBackend()
    diskCancelTimeout.drives = [drive]
    diskCancelTimeout.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .timedOut, details: "DA pending", dissenter: nil, callbackPending: true),
    ]
    var unmountCountForCancel = 0
    diskCancelTimeout.onUnmount = { _ in
        unmountCountForCancel += 1
        if unmountCountForCancel == 2 {
            cancelDuringRetry = true // Signal arrives right as DA times out!
        }
    }
    let cancelTimeoutOut = EjectEngine(disk: diskCancelTimeout, inspector: inspStillMounted, controller: MockProcessController(), clock: FakeClock())
        .remediateAndEject(drive, actions: [], isCancelled: { cancelDuringRetry })
    if case .failed(.timedOut, _, let repCT) = cancelTimeoutOut {
        check("cancellation during bounded retry never overwrites pending DA timeout (hadPendingTimeout=true)", repCT.hadPendingTimeout)
    } else {
        check("cancellation during bounded retry preserves pending DA timeout", false, "got \(cancelTimeoutOut)")
    }

    // Tri-state MediaKind classification (Sol Round 17 Blocking #3) + backwards-compatible Drive JSON decoding
    check("physical USB drive has mediaKind == .physical", drive.mediaKind == .physical && drive.isVerifiedPhysical && !drive.isDiskImage)
    let dmgDrive = Drive(id: "disk10", identity: drive.identity, volumes: [], mediaName: "Test", protocolName: "Virtual Interface", topology: .singleStore)
    check("Virtual Interface disk image has mediaKind == .diskImage", dmgDrive.mediaKind == .diskImage && dmgDrive.isDiskImage && !dmgDrive.isVerifiedPhysical)
    let unknownProtoDrive = Drive(id: "disk11", identity: drive.identity, volumes: [], mediaName: "Mystery", protocolName: nil, topology: .singleStore)
    check("missing protocolName classifies as .unknown (NEVER .physical)", unknownProtoDrive.mediaKind == .unknown && !unknownProtoDrive.isVerifiedPhysical && !unknownProtoDrive.isDiskImage)
    let customProtoDrive = Drive(id: "disk12", identity: drive.identity, volumes: [], mediaName: "iSCSI", protocolName: "iSCSI", topology: .singleStore)
    check("unrecognized protocolName classifies as .unknown (NEVER .physical)", customProtoDrive.mediaKind == .unknown && !customProtoDrive.isVerifiedPhysical)

    // Pre-Round-17 persisted recovery JSON (without mediaKind, isDiskImage, or requireExactAttachment) decodes cleanly!
    let legacyJSON = """
    [{"id":"disk4","identity":{"bsdName":"disk4","mediaUUID":"UUID-1","appearanceTime":1234.5,"volumeUUIDs":[]},"volumes":[],"mediaName":"LegacyUSB","protocolName":"USB","topology":"single_store"},
     {"id":"disk8","identity":{"bsdName":"disk8","mediaUUID":"UUID-2","appearanceTime":1235.5,"volumeUUIDs":[]},"volumes":[],"mediaName":"LegacyDMG","protocolName":"Disk Image","topology":"single_store"},
     {"id":"disk9","identity":{"bsdName":"disk9","mediaUUID":"UUID-3","appearanceTime":1236.5,"volumeUUIDs":[]},"volumes":[],"mediaName":"LegacyNil","topology":"single_store"}]
    """.data(using: .utf8)!
    let decodedLegacy = RecoveryStoreCodec.decodeDrives(from: legacyJSON)
    check("pre-Round-17 recovery JSON decodes cleanly with inferred MediaKind",
          decodedLegacy.count == 3
            && decodedLegacy[0].mediaKind == .physical
            && decodedLegacy[1].mediaKind == .diskImage
            && decodedLegacy[2].mediaKind == .unknown)

    // Sol Round 18 Non-Blocking #1 & Opus suggestions: mixed malformed array with `null` MUST NOT crash,
    // and Round-17 `isDiskImage: true` without `mediaKind`/`volumeUUIDs`/`requireExactAttachment` decodes cleanly!
    let mixedMalformedJSON = """
    [null, 123, "bad", [1, 2],
     {"id":"disk20","identity":{"bsdName":"disk20","mediaUUID":"UUID-20","appearanceTime":555.0},"volumes":[],"mediaName":"R17DMG","protocolName":null,"topology":"single_store","isDiskImage":true}]
    """.data(using: .utf8)!
    let decodedMixed = RecoveryStoreCodec.decodeDrives(from: mixedMalformedJSON)
    check("RecoveryStoreCodec handles null/primitive elements without crashing and decodes Round-17 isDiskImage",
          decodedMixed.count == 1
            && decodedMixed[0].mediaKind == .diskImage
            && decodedMixed[0].identity.volumeUUIDs.isEmpty
            && !decodedMixed[0].identity.requireExactAttachment)

    // Round-trip encode -> decode of nested disk image + Drive.with helper semantics
    let nestedRT = Drive(
        id: "disk21",
        identity: DriveIdentity(bsdName: "disk21", devicePath: nil, mediaUUID: "UUID-21", appearanceTime: 777.25, volumeUUIDs: []),
        volumes: [], mediaName: "nested.dmg", protocolName: "Disk Image", topology: .singleStore,
        mediaKind: .diskImage, nestedParentDriveName: "Backup"
    )
    if let encodedRT = RecoveryStoreCodec.encodeDrives([nestedRT]) {
        let decodedRT = RecoveryStoreCodec.decodeDrives(from: encodedRT)
        check("nested disk-image Drive round-trips mediaKind and nestedParentDriveName",
              decodedRT.count == 1
                && decodedRT[0].mediaKind == .diskImage
                && decodedRT[0].nestedParentDriveName == "Backup")
    } else {
        check("nested disk-image Drive round-trip encode", false)
    }
    let copiedKeep = nestedRT.with(identity: nestedRT.identity.requiringExactAttachment())
    let copiedClear = nestedRT.with(nestedParentDriveName: .some(nil))
    check("Drive.with(identity:) preserves mediaKind & nestedParentDriveName, and .some(nil) clears parent",
          copiedKeep.mediaKind == .diskImage
            && copiedKeep.nestedParentDriveName == "Backup"
            && copiedClear.nestedParentDriveName == nil)

    // Sol Round 18 Blocking #2: RecoveryTracker retains inconclusive startup candidates in memory & persistence,
    // does NOT offer them in menu until verified, and promotes them once a subsequent probe succeeds!
    var tracker = RecoveryTracker()
    tracker.loadInitialCandidates([nestedRT])
    check("startup load places candidate in unverifiedCandidates (NOT offered in unmountedPendingEject yet)",
          tracker.unmountedPendingEject.isEmpty
            && tracker.unverifiedCandidates["disk21"] != nil
            && tracker.needsPeriodicRecheck
            && tracker.allPersistedDrives.count == 1)

    let diskInconclusive = MockDiskBackend()
    diskInconclusive.attachmentHandler = { orig in .present(orig.with(topology: .unknown)) }
    let planInconclusive = RecoveryTracker.computePlan(snapshot: tracker.makeSnapshot(), disk: diskInconclusive)
    let resInconclusive = tracker.apply(planInconclusive)
    check("inconclusive .unknown startup probe retains candidate in unverifiedCandidates and persistence",
          !resInconclusive.changed
            && tracker.unmountedPendingEject.isEmpty
            && tracker.unverifiedCandidates["disk21"] != nil
            && tracker.allPersistedDrives.count == 1
            && tracker.needsPeriodicRecheck)

    // Now a subsequent re-probe succeeds with confirmed unmounted single-store -> promotes to unmountedPendingEject!
    let diskVerified = MockDiskBackend()
    diskVerified.attachmentHandler = { orig in .present(orig.with(volumes: [], topology: .singleStore)) }
    let planVerified = RecoveryTracker.computePlan(snapshot: tracker.makeSnapshot(), disk: diskVerified)
    let resVerified = tracker.apply(planVerified)
    check("subsequent verified probe promotes unverified candidate to unmountedPendingEject preserving nestedParentDriveName",
          resVerified.changed
            && tracker.unverifiedCandidates.isEmpty
            && tracker.unmountedPendingEject["disk21"]?.nestedParentDriveName == "Backup"
            && !tracker.needsPeriodicRecheck)

    // Pending timeout settling on unmounted .multiStore announces multi-store (NEVER still mounted!)
    var multiTracker = RecoveryTracker()
    multiTracker.recordPendingTimeout(nestedRT)
    let diskMultiSettled = MockDiskBackend()
    diskMultiSettled.attachmentHandler = { orig in .present(orig.with(volumes: [], topology: .multiStore)) }
    let planMulti = RecoveryTracker.computePlan(snapshot: multiTracker.makeSnapshot(), disk: diskMultiSettled)
    let resMulti = multiTracker.apply(planMulti)
    check("RecoveryTracker unmounted .multiStore timeout announces Disk Utility check (NEVER still mounted)",
          resMulti.changed
            && multiTracker.pendingTimeoutDrives.isEmpty
            && multiTracker.unmountedPendingEject.isEmpty
            && resMulti.announcements.count == 1
            && resMulti.announcements[0].recordMessage.contains("unmounted")
            && !resMulti.announcements[0].recordMessage.contains("still mounted"))

    // Sol Round 19 Blocking #1 + Opus test suggestion: Direct production-path tests for
    // `LiveDiskBackend.classifyAttachment` covering DA lookup failure, attached-but-undescribed
    // unmounted disks, mount-path reuse, missing live timestamp, and independent IOKit absence!
    let origAttached = makeDrive(bsd: "disk30", volName: "Backup", volPath: "/Volumes/Backup", mediaUUID: "UUID-30", volUUID: "V-30", devicePath: "IO:/30", appearanceTime: 1000.0)
    let otherAtSameMount = makeDrive(bsd: "disk31", volName: "Backup", volPath: "/Volumes/Backup", mediaUUID: "UUID-31", volUUID: "V-31", devicePath: "IO:/31", appearanceTime: 2000.0)
    // 1. Attached, unmounted disk whose DA description is unavailable (`ioMediaPresent: true`) while another disk took `/Volumes/Backup` -> MUST be inconclusive `.present(.unknown)` (NEVER `.disconnected` or `.replaced`)!
    if case .present(let indet1) = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [otherAtSameMount],
        wholeDiskProbe: { .descriptionUnavailable(ioMediaPresent: true) }
    ) {
        check("production classifyAttachment: DA description unavailable with ioMediaPresent=true returns inconclusive (NEVER .replaced/.disconnected)",
              indet1.topology == .unknown)
    } else {
        check("production classifyAttachment: DA description unavailable with ioMediaPresent=true", false)
    }
    // 2. DASession creation failed -> MUST return inconclusive `.present(.unknown)`!
    if case .present(let indet2) = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [],
        wholeDiskProbe: { .sessionFailed }
    ) {
        check("production classifyAttachment: DASession failure returns inconclusive .present(.unknown)", indet2.topology == .unknown)
    } else {
        check("production classifyAttachment: DASession failure", false)
    }
    // 3. Unmounted original still attached while another disk took `/Volumes/Backup` -> `.present(volumes: [])`!
    if case .present(let unmPres) = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [otherAtSameMount],
        wholeDiskProbe: { .described(identity: origAttached.identity, topology: .singleStore, hasMountedVolumes: false, mediaName: "Backup", protocolName: "USB") }
    ) {
        check("production classifyAttachment: unmounted original still present despite mount-path reuse by another disk",
              unmPres.volumes.isEmpty && unmPres.topology == .singleStore)
    } else {
        check("production classifyAttachment: unmounted original despite mount-path reuse", false)
    }
    // 4. Same BSD with matching mediaUUID & missing live appearanceTime under strict mode -> inconclusive (NEVER `.replaced`)!
    let liveMissingTS = DriveIdentity(bsdName: "disk30", devicePath: "IO:/30", mediaUUID: "UUID-30", appearanceTime: nil, volumeUUIDs: [])
    if case .present(let noTsPres) = LiveDiskBackend.classifyAttachment(
        original: origAttached.with(identity: origAttached.identity.requiringExactAttachment()), liveDrives: [],
        wholeDiskProbe: { .described(identity: liveMissingTS, topology: .singleStore, hasMountedVolumes: false, mediaName: "Backup", protocolName: "USB") }
    ) {
        check("production classifyAttachment: strict mode with missing live timestamp & matching mediaUUID returns inconclusive (NEVER .replaced)",
              noTsPres.topology == .unknown)
    } else {
        check("production classifyAttachment: missing live timestamp returns inconclusive", false)
    }
    // 5. Independently confirmed absent (`ioMediaPresent: false`) with no overlap -> `.disconnected`!
    if case .disconnected = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [],
        wholeDiskProbe: { .descriptionUnavailable(ioMediaPresent: false) }
    ) {
        check("production classifyAttachment: confirmed IOKit absence returns .disconnected", true)
    } else {
        check("production classifyAttachment: confirmed IOKit absence returns .disconnected", false)
    }
    // 6. Independently confirmed absent (`ioMediaPresent: false`) with contradictory disk taking `/Volumes/Backup` -> `.replaced`!
    if case .replaced(let repl) = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [otherAtSameMount],
        wholeDiskProbe: { .descriptionUnavailable(ioMediaPresent: false) }
    ) {
        check("production classifyAttachment: confirmed absence + contradictory mount takeover returns .replaced", repl.id == "disk31")
    } else {
        check("production classifyAttachment: confirmed absence + contradictory mount takeover returns .replaced", false)
    }

    // Sol Round 20 Blocking #1: IOKit probe-boundary tests — kernel error or invalidated iterator
    // MUST return nil (indeterminate -> fail closed) and NEVER false (confirmed absence)!
    check("IOKit probe boundary: non-KERN_SUCCESS error returns nil (NEVER false)",
          LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_FAILURE, iteratorIsNull: true, foundMatch: false, iteratorValid: true) == nil)
    check("IOKit probe boundary: empty scan with invalidated non-null iterator returns nil (NEVER false)",
          LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_SUCCESS, iteratorIsNull: false, foundMatch: false, iteratorValid: false) == nil)
    check("IOKit probe boundary: KERN_SUCCESS with match returns true",
          LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_SUCCESS, iteratorIsNull: false, foundMatch: true, iteratorValid: true) == true)
    check("IOKit probe boundary: KERN_SUCCESS with null iterator returns false (confirmed absent)",
          LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_SUCCESS, iteratorIsNull: true, foundMatch: false, iteratorValid: true) == false)
    check("IOKit probe boundary: KERN_SUCCESS with valid empty iterator returns false (confirmed absent)",
          LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_SUCCESS, iteratorIsNull: false, foundMatch: false, iteratorValid: true) == false)
    check("IOKit live probe: existing BSD disk0 returns true",
          LiveDiskBackend().ioMediaExists(forBSDName: "disk0") == true)
    check("IOKit live probe: nonexistent BSD disk999999 returns false (confirmed absent)",
          LiveDiskBackend().ioMediaExists(forBSDName: "disk999999") == false)
    if case .present(let errPres) = LiveDiskBackend.classifyAttachment(
        original: origAttached, liveDrives: [otherAtSameMount],
        wholeDiskProbe: {
            .descriptionUnavailable(
                ioMediaPresent: LiveDiskBackend.interpretIOKitMatchingResult(kernResult: KERN_FAILURE, iteratorIsNull: true, foundMatch: false, iteratorValid: true)
            )
        }
    ) {
        check("IOKit lookup failure feeds nil into classifyAttachment and fails closed (NEVER .disconnected/.replaced)",
              errPres.topology == .unknown)
    } else {
        check("IOKit lookup failure feeds nil into classifyAttachment", false)
    }

    // Sol Round 20 Non-Blocking #1: Mount-path takeover by different BSD name reports volume-path reuse (NOT BSD reuse)!
    let diskMountTakeover = MockDiskBackend()
    diskMountTakeover.attachmentHandler = { _ in .replaced(otherAtSameMount) }
    let origTimeout30 = EjectOutcome.failed(.timedOut, "still pending", EjectReport(
        drive: origAttached, stopAttempts: [], nestedImagesEjected: [],
        timeMachineStopped: false, finderWindowsClosed: false,
        osReportedBusy: false, hadPendingTimeout: true, pendingRecoveryDrive: nil,
        inspection: nil, availableRemediation: nil, notes: []
    ))
    let recMountTakeover = EjectEngine(disk: diskMountTakeover, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
        .reconcilePendingTimeoutOutcome(origTimeout30, originalDrive: origAttached)
    if case .replaced(let repMT) = recMountTakeover {
        let note = repMT.notes.last ?? ""
        check("reconcilePendingTimeoutOutcome distinguishes mount-path takeover (disk31) from BSD reuse (disk30)",
              note.contains("disk31") && note.contains("volume path") && !note.contains("disk30 is now occupied"))
    } else {
        check("reconcilePendingTimeoutOutcome distinguishes mount-path takeover", false)
    }
    var mtTracker = RecoveryTracker()
    mtTracker.recordPendingTimeout(origAttached)
    let mtPlan = RecoveryTracker.computePlan(snapshot: mtTracker.makeSnapshot(), disk: diskMountTakeover)
    let mtRes = mtTracker.apply(mtPlan)
    check("RecoveryTracker distinguishes mount-path takeover (disk31) from BSD reuse (disk30)",
          mtRes.announcements.count == 1
            && mtRes.announcements[0].recordMessage.contains("disk31")
            && mtRes.announcements[0].recordMessage.contains("volume path")
            && !mtRes.announcements[0].recordMessage.contains("disk30 is now occupied"))

    // Sol Round 19 Blocking #2: GUI RecoveryTracker enforces exact-attachment policy (NEVER falls back
    // to non-strict probe when original appearanceTime is missing; directs user to Disk Utility)!
    var noTsTracker = RecoveryTracker()
    let noTsTimeoutDrive = Drive(
        id: "disk32",
        identity: DriveIdentity(bsdName: "disk32", devicePath: nil, mediaUUID: "UUID-32", appearanceTime: nil, volumeUUIDs: []),
        volumes: [], mediaName: "NoTimestamp", protocolName: "USB", topology: .singleStore
    )
    noTsTracker.recordPendingTimeout(noTsTimeoutDrive)
    let diskEmptyForNoTS = MockDiskBackend() // even if disk isn't listed, MUST NOT announce "no longer attached"!
    let planNoTS = RecoveryTracker.computePlan(snapshot: noTsTracker.makeSnapshot(), disk: diskEmptyForNoTS)
    let resNoTS = noTsTracker.apply(planNoTS)
    check("RecoveryTracker timeout without appearanceTime reports unverifiable Disk Utility guidance (NEVER 'no longer attached' or retry)",
          resNoTS.changed
            && noTsTracker.pendingTimeoutDrives.isEmpty
            && noTsTracker.unmountedPendingEject.isEmpty
            && resNoTS.announcements.count == 1
            && resNoTS.announcements[0].recordMessage.contains("could not be verified")
            && !resNoTS.announcements[0].recordMessage.contains("no longer attached"))

    // Sol Round 19 Non-Blocking #1: Mutually exclusive retry/timeout states + generation guard!
    var genTracker = RecoveryTracker()
    genTracker.recordUnmountedPendingEject(nestedRT)
    check("retry-ready entry starts in unmountedPendingEject", genTracker.unmountedPendingEject["disk21"] != nil)
    // Snapshot taken while retry is ready -> suppose background probe saw `.disconnected`
    let staleSnap = genTracker.makeSnapshot()
    let diskDiscForGen = MockDiskBackend()
    diskDiscForGen.attachmentHandler = { _ in .disconnected }
    let stalePlan = RecoveryTracker.computePlan(snapshot: staleSnap, disk: diskDiscForGen)
    // Meanwhile, a Retry Physical Eject times out on the SAME attachment!
    genTracker.recordPendingTimeout(nestedRT)
    check("recordPendingTimeout hides stale retry item (mutually exclusive states)",
          genTracker.unmountedPendingEject["disk21"] == nil && genTracker.pendingTimeoutDrives["disk21"] != nil)
    // Snapshot for timeout taken -> then another newer timeout supersedes it on the same attachment!
    let olderTimeoutSnap = genTracker.makeSnapshot()
    let olderTimeoutPlan = RecoveryTracker.computePlan(snapshot: olderTimeoutSnap, disk: diskDiscForGen)
    genTracker.recordPendingTimeout(nestedRT) // bumps generation!
    let applyStale1 = genTracker.apply(stalePlan)
    let applyStale2 = genTracker.apply(olderTimeoutPlan)
    check("generation guard rejects stale reconciliation plans for newer timeout on the SAME attachment",
          !applyStale1.changed && !applyStale2.changed && genTracker.pendingTimeoutDrives["disk21"] != nil)

    // 10c. Sol Round 9 & 10 Blocking #1: remediateAndEject ALWAYS retries normal eject first —
    // BOTH with approved actions AND with empty selection `actions: []` (even when a verified
    // indexer appears in lsof, normal eject succeeds with ZERO SIGTERM)!
    let diskAlreadyFree = MockDiskBackend()
    diskAlreadyFree.drives = [drive]
    let ctrlAlreadyFree = MockProcessController()
    let dummyTarget = ApprovedProcessTarget(
        instanceID: ProcessInstanceID(pid: 777, startTimeSec: 1, startTimeUsec: 0, executablePath: "/usr/bin/tail"),
        displayName: "tail", category: .cliProcess, bundleIdentifier: nil
    )
    let freeFirstOut = EjectEngine(disk: diskAlreadyFree, inspector: MockProcessInspector(), controller: ctrlAlreadyFree, clock: FakeClock())
        .remediateAndEject(drive, actions: [.stopCLIProcesses(targets: [dummyTarget])])
    if case .ejected = freeFirstOut {
        check("remediateAndEject ejects immediately with zero stops when drive is already free",
              ctrlAlreadyFree.terminatedPIDs.isEmpty && ctrlAlreadyFree.quitAppPIDs.isEmpty)
    } else {
        check("remediateAndEject retries normal eject before stopping jobs", false, "got \(freeFirstOut)")
    }

    let diskEmptySel = MockDiskBackend()
    diskEmptySel.drives = [drive]
    let ctrlEmptySel = MockProcessController()
    let emptySelOut = EjectEngine(disk: diskEmptySel, inspector: inspStillMounted, controller: ctrlEmptySel, clock: FakeClock())
        .remediateAndEject(drive, actions: [])
    if case .ejected = emptySelOut {
        check("remediateAndEject with empty selection tries normal eject first and sends zero indexer SIGTERM",
              ctrlEmptySel.terminatedPIDs.isEmpty && ctrlEmptySel.quitAppPIDs.isEmpty)
    } else {
        check("remediateAndEject with empty selection tries normal eject first", false, "got \(emptySelOut)")
    }

    let diskLocalBusyWait = MockDiskBackend()
    diskLocalBusyWait.autoClearVolumesOnUnmount = false
    diskLocalBusyWait.drives = [drive]
    let localBusyWaitOut = EjectEngine(disk: diskLocalBusyWait, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).waitAndEject(drive, timeout: 3)
    if case .timedOut(let repLocal) = localBusyWaitOut {
        check("passive wait timeout report is diagnostic-only (osReportedBusy=false, availableRemediation=nil)",
              !repLocal.osReportedBusy && repLocal.availableRemediation == nil)
    } else {
        check("passive wait with locally-generated busy times out cleanly", false, "got \(localBusyWaitOut)")
    }

    // 10d. Sol Round 10 Blocking #3: passive wait stops immediately on OS `.timedOut` (never submits overlapping OS unmount!)
    let diskOSTimeout = MockDiskBackend()
    diskOSTimeout.drives = [drive]
    diskOSTimeout.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .timedOut, details: "OS unmount timed out", dissenter: nil),
        DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil),
    ]
    let osTimeoutOut = EjectEngine(disk: diskOSTimeout, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).waitAndEject(drive, timeout: 60)
    if case .failed(.timedOut, _, _) = osTimeoutOut {
        checkEqual("passive wait stops immediately on OS .timedOut without overlapping unmount", diskOSTimeout.unmountCalls.count, 1)
    } else {
        check("passive wait stops immediately on OS .timedOut", false, "got \(osTimeoutOut)")
    }

    // 11. Sol Non-blocking #2: drive changing DURING slow Finder probe aborts closeFinderWindows!
    let diskSwapDuringFinder = MockDiskBackend()
    let replacementDrive = makeDrive(bsd: "disk4", volName: "Other", volPath: "/Volumes/Other", mediaUUID: "UUID-2", volUUID: "V2", devicePath: "IO:/2", appearanceTime: 200.0)
    diskSwapDuringFinder.drives = [drive]
    diskSwapDuringFinder.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil)]
    let inspSwapFinder = MockProcessInspector()
    var swapScanCount = 0
    inspSwapFinder.scanHandler = {
        swapScanCount += 1
        if swapScanCount == 2 {
            // Simulate drive replaced DURING the focused Finder copy-check lsof scan!
            diskSwapDuringFinder.drives = [replacementDrive]
        }
        return LsofScanResult(processes: [RawLsofProcess(pid: 302, command: "Finder", uid: 501, handles: [
            OpenFileHandle(fdType: "3", fileType: "DIR", accessMode: .read, path: "/Volumes/Backup")
        ])], completeness: .completeForCurrentUser, diagnostics: [])
    }
    inspSwapFinder.processInfoByPID[302] = makeInfo(pid: 302, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder", name: "Finder", regularApp: true, appName: "Finder", bundleID: "com.apple.finder")
    let ctrlSwapFinder = MockProcessController()
    var swapFinderOpts = EjectOptions()
    swapFinderOpts.closeFinderWindows = true
    _ = EjectEngine(disk: diskSwapDuringFinder, inspector: inspSwapFinder, controller: ctrlSwapFinder, clock: FakeClock()).performEject(drive, options: swapFinderOpts)
    check("drive replacement during Finder lsof scan aborts closeFinderWindows", !ctrlSwapFinder.finderClosedCalled)
}

func testDryRunNeverReportsEjected() {
    let drive = makeDrive()
    let disk = MockDiskBackend()
    disk.drives = [drive]

    var opts = EjectOptions()
    opts.dryRun = true

    let engine = EjectEngine(disk: disk, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
    let clearOut = engine.performEject(drive, options: opts)
    if case .dryRunClear = clearOut {
        check("clear dry run returns .dryRunClear with 0 disk calls", disk.unmountCalls.isEmpty && disk.ejectCalls.isEmpty)
    } else {
        check("clear dry run returns .dryRunClear (NEVER .ejected)", false, "got \(clearOut)")
    }

    let badInsp = MockProcessInspector()
    badInsp.scanHandler = { LsofScanResult(processes: [], completeness: .timedOut, diagnostics: ["lsof timed out"]) }
    let engine2 = EjectEngine(disk: disk, inspector: badInsp, controller: MockProcessController(), clock: FakeClock())
    let uncOut = engine2.performEject(drive, options: opts)
    if case .dryRunUncertain = uncOut {
        check("incomplete scan dry run returns .dryRunUncertain (exit 2)", uncOut.exitCode == .blocked)
    } else {
        check("incomplete scan dry run returns .dryRunUncertain", false, "got \(uncOut)")
    }
}

func testUnmountOkEjectFailAndDisconnectAndNonBusy() {
    let drive = makeDrive()
    let disk1 = MockDiskBackend()
    disk1.drives = [drive]
    disk1.unmountResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    disk1.ejectResults = [DiskOperationResult(succeeded: false, failureClass: .ioError, details: "Eject failed", dissenter: nil)]
    let out1 = EjectEngine(disk: disk1, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(drive)
    if case .unmountedButEjectFailed(.ioError, _, _) = out1 {
        check("unmount ok + eject fail -> .unmountedButEjectFailed (NEVER .ejected)", true)
    } else {
        check("unmount ok + eject fail -> .unmountedButEjectFailed", false, "got \(out1)")
    }

    let disk2 = MockDiskBackend()
    disk2.drives = [drive]
    disk2.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil)]
    disk2.onUnmount = { _ in disk2.drives = [] }
    let out2 = EjectEngine(disk: disk2, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock()).performEject(drive)
    if case .disconnected = out2 {
        check("disconnect during failed unmount -> .disconnected (NEVER .ejected)", true)
    } else {
        check("disconnect during failed unmount -> .disconnected", false, "got \(out2)")
    }

    let disk3 = MockDiskBackend()
    disk3.drives = [drive]
    disk3.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .permissionDenied, details: "Permission denied", dissenter: nil)]
    let ctrl3 = MockProcessController()
    let out3 = EjectEngine(disk: disk3, inspector: MockProcessInspector(), controller: ctrl3, clock: FakeClock()).performEject(drive)
    if case .failed(.permissionDenied, _, _) = out3 {
        check("non-busy failure skips process signaling", ctrl3.terminatedPIDs.isEmpty && ctrl3.quitAppPIDs.isEmpty)
    } else {
        check("non-busy failure returns .failed", false, "got \(out3)")
    }
}

func testRemediationAppPlusPostQuitIndexerAndBoundedRetry() {
    let drive = makeDrive()
    let disk = MockDiskBackend()
    disk.drives = [drive]
    // Pre-remediation check fails busy; first post-remediation settle attempt fails busy; second succeeds!
    disk.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy by Preview", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "settling", dissenter: nil),
        DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil),
    ]
    disk.ejectResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]

    let mdPath = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared"
    let previewPath = "/System/Applications/Preview.app/Contents/MacOS/Preview"
    let previewInst = ProcessInstanceID(pid: 810, startTimeSec: 50, startTimeUsec: 0, executablePath: previewPath)

    let insp = MockProcessInspector()
    var scanIndex = 0
    insp.scanHandler = {
        scanIndex += 1
        if scanIndex == 1 {
            return LsofScanResult(
                processes: [RawLsofProcess(pid: 810, command: "Preview", uid: 501, handles: [
                    OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/pic.png")
                ])],
                completeness: .completeForCurrentUser, diagnostics: []
            )
        } else {
            return LsofScanResult(
                processes: [RawLsofProcess(pid: 820, command: "mdworker_shared", uid: 501, handles: [
                    OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/pic.png")
                ])],
                completeness: .completeForCurrentUser, diagnostics: []
            )
        }
    }
    insp.processInfoByPID[810] = makeInfo(pid: 810, path: previewPath, name: "Preview", startSec: 50, regularApp: true, appName: "Preview", bundleID: "com.apple.Preview")
    insp.processInfoByPID[820] = makeInfo(pid: 820, path: mdPath, name: "mdworker_shared", startSec: 55)

    let ctrl = MockProcessController()
    let clock = FakeClock()
    let engine = EjectEngine(disk: disk, inspector: insp, controller: ctrl, clock: clock)
    let target = ApprovedProcessTarget(instanceID: previewInst, displayName: "Preview", category: .guiApp, bundleIdentifier: "com.apple.Preview")

    let outcome = engine.remediateAndEject(drive, actions: [.quitApps(targets: [target])])
    if case .ejected(let report) = outcome {
        check("remediateAndEject quits Preview, auto-stops post-quit indexer once, retries, and ejects",
              ctrl.quitAppPIDs == [810] && ctrl.terminatedPIDs == [820] && disk.unmountCalls.count == 3 && report.exitedNames == ["Preview", "mdworker_shared"])
    } else {
        check("remediateAndEject app + post-quit indexer succeeds", false, "got \(outcome)")
    }
}

func testRemediationRejectsStaleIdentityAndCategoryChangeAndGuards() {
    let drive = makeDrive()
    let disk = MockDiskBackend()
    disk.drives = [drive]
    disk.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
    ]

    let insp = MockProcessInspector()
    insp.scanHandler = {
        LsofScanResult(
            processes: [
                RawLsofProcess(pid: 700, command: "tail", uid: 501, handles: [
                    OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/f")
                ]),
                RawLsofProcess(pid: 701, command: "DesktopServicesHelper", uid: 501, handles: [
                    OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .write, path: "/Volumes/Backup/copy.bin")
                ])
            ],
            completeness: .completeForCurrentUser, diagnostics: []
        )
    }
    insp.processInfoByPID[700] = makeInfo(pid: 700, path: "/usr/bin/tail", name: "tail", startSec: 99)
    insp.processInfoByPID[701] = makeInfo(pid: 701, path: "/System/Library/PrivateFrameworks/DesktopServicesPriv.framework/Versions/A/Resources/DesktopServicesHelper", name: "DesktopServicesHelper", startSec: 20)
    insp.tmState = TimeMachineState(
        status: .runningOtherOrUnconfirmedTarget, isRunning: true, percent: 0.5,
        activeDestinationMountPoint: "/Volumes/OtherTM", targetsThisDrive: false,
        destinationMountPoints: ["/Volumes/Backup", "/Volumes/OtherTM"]
    )

    let ctrl = MockProcessController()
    let engine = EjectEngine(disk: disk, inspector: insp, controller: ctrl, clock: FakeClock())

    let staleTarget = ApprovedProcessTarget(
        instanceID: ProcessInstanceID(pid: 700, startTimeSec: 10, startTimeUsec: 0, executablePath: "/usr/bin/tail"),
        displayName: "tail", category: .cliProcess, bundleIdentifier: nil
    )

    let outcome = engine.remediateAndEject(drive, actions: [
        .stopCLIProcesses(targets: [staleTarget]),
        .closeFinderWindows,
        .stopTimeMachineBackup
    ])

    if case .blocked(_, _, let report) = outcome {
        check("stale PID approval skipped without signaling", ctrl.terminatedPIDs.isEmpty && report.stopAttempts.first?.status == .skippedIdentityChanged)
        check("Finder copy starting after dialog blocks closeFinderWindows", !ctrl.finderClosedCalled)
        check("Time Machine on different drive refuses stopbackup", !ctrl.tmStopCalled)
    } else {
        check("remediateAndEject guards keep drive blocked safely", false, "got \(outcome)")
    }

    let multiDrive = makeDrive(isMultiStore: true)
    let multiDisk = MockDiskBackend()
    multiDisk.drives = [multiDrive]
    let multiOut = EjectEngine(disk: multiDisk, inspector: MockProcessInspector(), controller: MockProcessController(), clock: FakeClock())
        .remediateAndEject(multiDrive, actions: [])
    if case .failed(.unsupportedTopology, _, _) = multiOut {
        check("remediateAndEject enforces multi-store refusal", true)
    } else {
        check("remediateAndEject enforces multi-store refusal", false, "got \(multiOut)")
    }

    var cancelNow = false
    let ctrlCancel = MockProcessController()
    let inspCancel = MockProcessInspector()
    let p1 = ProcessInstanceID(pid: 601, startTimeSec: 1, startTimeUsec: 0, executablePath: "/usr/bin/tail")
    let p2 = ProcessInstanceID(pid: 602, startTimeSec: 1, startTimeUsec: 0, executablePath: "/usr/bin/tail")
    inspCancel.scanHandler = {
        LsofScanResult(processes: [
            RawLsofProcess(pid: 601, command: "tail", uid: 501, handles: [OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/1")]),
            RawLsofProcess(pid: 602, command: "tail", uid: 501, handles: [OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/2")])
        ], completeness: .completeForCurrentUser, diagnostics: [])
    }
    inspCancel.processInfoByPID[601] = makeInfo(pid: 601, path: "/usr/bin/tail", name: "tail", startSec: 1)
    inspCancel.processInfoByPID[602] = makeInfo(pid: 602, path: "/usr/bin/tail", name: "tail", startSec: 1)
    ctrlCancel.terminateResult = { h, inst, _ in
        cancelNow = true
        return StopAttemptResult(pid: inst.pid, displayName: h.displayName, method: "SIGTERM", status: .exited, detail: nil)
    }
    let cancelDisk = MockDiskBackend()
    cancelDisk.drives = [drive]
    cancelDisk.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil)]
    let cancelOut = EjectEngine(disk: cancelDisk, inspector: inspCancel, controller: ctrlCancel, clock: FakeClock())
        .remediateAndEject(drive, actions: [
            .stopCLIProcesses(targets: [
                ApprovedProcessTarget(instanceID: p1, displayName: "tail", category: .cliProcess, bundleIdentifier: nil),
                ApprovedProcessTarget(instanceID: p2, displayName: "tail", category: .cliProcess, bundleIdentifier: nil)
            ])
        ], isCancelled: { cancelNow })
    if case .cancelled = cancelOut {
        checkEqual("cancellation between actions stops before second PID", ctrlCancel.terminatedPIDs, [601])
    } else {
        check("cancellation between actions returns .cancelled", false, "got \(cancelOut)")
    }
}

func testAutoStopNeverLoopsAndLiveControllerIdentitySafety() {
    let drive = makeDrive()
    let disk = MockDiskBackend()
    disk.drives = [drive]
    disk.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
    ]
    let mdPath = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared"
    let insp = MockProcessInspector()
    var scans = 0
    insp.scanHandler = {
        scans += 1
        let pid: pid_t = scans == 1 ? 500 : 501
        return LsofScanResult(
            processes: [RawLsofProcess(pid: pid, command: "mdworker_shared", uid: 501, handles: [
                OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/x")
            ])],
            completeness: .completeForCurrentUser, diagnostics: []
        )
    }
    insp.processInfoByPID[500] = makeInfo(pid: 500, path: mdPath, name: "mdworker_shared", startSec: 1)
    insp.processInfoByPID[501] = makeInfo(pid: 501, path: mdPath, name: "mdworker_shared", startSec: 2)
    let ctrl = MockProcessController()
    let out = EjectEngine(disk: disk, inspector: insp, controller: ctrl, clock: FakeClock()).performEject(drive)
    if case .blocked = out {
        checkEqual("auto-stop signals original PID once and never loops on relaunch", ctrl.terminatedPIDs, [500])
    } else {
        check("auto-stop does not loop on relaunch", false, "got \(out)")
    }

    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/bin/sleep")
    child.arguments = ["30"]
    try! child.run()
    defer {
        if child.isRunning {
            kill(child.processIdentifier, SIGKILL)
            child.waitUntilExit()
        }
    }
    let realPID = child.processIdentifier

    let liveInsp = MockProcessInspector()
    liveInsp.uid = getuid()
    liveInsp.euid = geteuid()
    liveInsp.processInfoByPID[realPID] = makeInfo(pid: realPID, uid: getuid(), path: "/bin/sleep", name: "sleep", startSec: 99999)
    let liveCtrl = LiveProcessController(inspector: liveInsp)

    let expectedOld = ProcessInstanceID(pid: realPID, startTimeSec: 11111, startTimeUsec: 0, executablePath: "/bin/sleep")
    let holder = Holder(
        pid: realPID, uid: getuid(), processName: "sleep", displayName: "sleep",
        executablePath: "/bin/sleep", bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
        owningAppInstanceID: nil, instanceID: expectedOld, category: .cliProcess, source: .lsof,
        isAppleSigned: true, handles: [OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/X/a")],
        guidance: ""
    )

    let resMismatch = liveCtrl.gracefullyTerminateProcess(
        holder: holder, expectedInstance: expectedOld, volumePaths: ["/Volumes/X"],
        timeout: 2.0, requireAppleSignedAllowlist: false, verifyDriveStillValid: { true }, isCancelled: { false }
    )
    check("LiveProcessController rejects start-time mismatch and leaves real child alive",
          resMismatch.status == .skippedIdentityChanged && child.isRunning)

    let resEmptyVols = liveCtrl.gracefullyTerminateProcess(
        holder: holder, expectedInstance: expectedOld, volumePaths: [],
        timeout: 2.0, requireAppleSignedAllowlist: false, verifyDriveStillValid: { true }, isCancelled: { false }
    )
    check("LiveProcessController refuses SIGTERM when volumePaths is empty (unmounted-at-dispatch)",
          resEmptyVols.status == .releasedVolume && child.isRunning)

    let resEmptyQuit = liveCtrl.gracefullyQuitGUIApp(
        holder: holder, expectedAppInstance: expectedOld, volumePaths: [],
        timeout: 2.0, verifyDriveStillValid: { true }, isCancelled: { false }
    )
    check("LiveProcessController refuses Quit when volumePaths is empty (unmounted-at-dispatch)",
          resEmptyQuit.status == .releasedVolume && child.isRunning)

    let resDriveChanged = liveCtrl.gracefullyTerminateProcess(
        holder: holder, expectedInstance: expectedOld, volumePaths: ["/Volumes/X"],
        timeout: 2.0, requireAppleSignedAllowlist: false, verifyDriveStillValid: { false }, isCancelled: { false }
    )
    check("LiveProcessController rejects drive change after hold probe and leaves real child alive",
          resDriveChanged.status == .skippedIdentityChanged && child.isRunning)

    liveInsp.probeHandler = { _ in .failed("lsof timed out") }
    let resProbeFail = liveCtrl.gracefullyTerminateProcess(
        holder: holder, expectedInstance: expectedOld, volumePaths: ["/Volumes/X"],
        timeout: 2.0, requireAppleSignedAllowlist: false, verifyDriveStillValid: { true }, isCancelled: { false }
    )
    check("LiveProcessController returns .probeFailed on lsof error and leaves real child alive",
          resProbeFail.status == .probeFailed && child.isRunning)

    liveInsp.probeHandler = { _ in
        .holding(handles: [OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .write, path: "/Volumes/X/a")])
    }
    let resReadToWrite = liveCtrl.gracefullyTerminateProcess(
        holder: holder, expectedInstance: expectedOld, volumePaths: ["/Volumes/X"],
        timeout: 2.0, requireAppleSignedAllowlist: true, verifyDriveStillValid: { true }, isCancelled: { false }
    )
    check("LiveProcessController rejects read->write transition for auto-stop and leaves real child alive",
          resReadToWrite.status == .skippedPolicyRejected && child.isRunning)
}

func testPassiveWaitPeriodicProbeAndDeadlineAndPermanentError() {
    let drive = makeDrive()

    let disk1 = MockDiskBackend()
    disk1.drives = [drive]
    disk1.unmountResults = [DiskOperationResult(succeeded: false, failureClass: .ioError, details: "I/O error", dissenter: nil)]
    let ctrl1 = MockProcessController()
    let clock1 = FakeClock()
    let out1 = EjectEngine(disk: disk1, inspector: MockProcessInspector(), controller: ctrl1, clock: clock1).waitAndEject(drive, timeout: 60)
    if case .failed(.ioError, _, _) = out1 {
        check("passive wait exits immediately on permanent I/O error with 0 signals", ctrl1.terminatedPIDs.isEmpty && clock1.sleepCalls.isEmpty)
    } else {
        check("passive wait exits on permanent error", false, "got \(out1)")
    }

    let disk2 = MockDiskBackend()
    disk2.drives = [drive]
    let insp2 = MockProcessInspector()
    insp2.scanHandler = {
        LsofScanResult(
            processes: [RawLsofProcess(pid: 900, command: "watcher", uid: 501, handles: [
                OpenFileHandle(fdType: "3", fileType: "REG", accessMode: .read, path: "/Volumes/Backup/dir")
            ])],
            completeness: .completeForCurrentUser, diagnostics: []
        )
    }
    insp2.processInfoByPID[900] = makeInfo(pid: 900, path: "/usr/local/bin/watcher", name: "watcher", appleSigned: false)
    let ctrl2 = MockProcessController()
    let clock2 = FakeClock()
    let out2 = EjectEngine(disk: disk2, inspector: insp2, controller: ctrl2, clock: clock2).waitAndEject(drive, timeout: 120)
    if case .ejected = out2 {
        check("passive wait periodic OS probe clears non-blocking watcher without signaling", ctrl2.terminatedPIDs.isEmpty && clock2.now() >= 1030.0)
    } else {
        check("passive wait periodic OS probe clears non-blocking watcher", false, "got \(out2)")
    }

    let disk3 = MockDiskBackend()
    disk3.drives = [drive]
    let clock3 = FakeClock()
    let insp3 = MockProcessInspector()
    insp3.scanHandler = {
        clock3.current += 15.0
        return LsofScanResult(processes: [], completeness: .completeForCurrentUser, diagnostics: [])
    }
    let out3 = EjectEngine(disk: disk3, inspector: insp3, controller: MockProcessController(), clock: clock3).waitAndEject(drive, timeout: 10)
    if case .timedOut(let rep3) = out3 {
        check("passive wait checks deadline after inspection before starting unmount", disk3.unmountCalls.isEmpty)
        check("passive wait timeout before any OS busy result is diagnostic-only", !rep3.osReportedBusy && rep3.availableRemediation == nil)
    } else {
        check("passive wait honors deadline after inspection", false, "got \(out3)")
    }
}

func testRefusesRootAndAmbiguousTargetsAndCancellation() {
    let drive = makeDrive()
    let disk = MockDiskBackend()
    disk.drives = [drive]

    let rootInsp = MockProcessInspector()
    rootInsp.euid = 0
    if case .failed(.permissionDenied, _, _) = EjectEngine(disk: disk, inspector: rootInsp, controller: MockProcessController(), clock: FakeClock()).performEject(drive) {
        check("refuses execution as root", true)
    } else {
        check("refuses execution as root", false)
    }

    let d1 = makeDrive(bsd: "disk4", volName: "NO NAME", volPath: "/Volumes/NO NAME", mediaUUID: "M1", volUUID: "V1")
    let d2 = makeDrive(bsd: "disk5", volName: "NO NAME", volPath: "/Volumes/NO NAME 1", mediaUUID: "M2", volUUID: "V2")
    if case .ambiguous(let matches) = resolveTarget("NO NAME", in: [d1, d2]) {
        checkEqual("ambiguous volume name rejected with both matches", matches.count, 2)
    } else {
        check("ambiguous volume name rejected", false)
    }
    if case .matched(let matched) = resolveTarget("/Volumes/NO NAME 1", in: [d1, d2]) {
        checkEqual("exact mount path disambiguates identical volume names", matched.id, "disk5")
    } else {
        check("exact mount path disambiguates", false)
    }

    let ctrl = MockProcessController()
    let cancelOut = EjectEngine(disk: disk, inspector: MockProcessInspector(), controller: ctrl, clock: FakeClock()).performEject(drive, isCancelled: { true })
    if case .cancelled = cancelOut {
        check("immediate cancellation performs zero disk or process side effects", disk.unmountCalls.isEmpty && ctrl.terminatedPIDs.isEmpty)
    } else {
        check("immediate cancellation returns .cancelled", false)
    }
}

func testV1ReleaseEdgeCasesAndPresentationHelpers() {
    // 1. lsof parser: Unicode (emoji, accented NFC/NFD, CJK), spaces, parentheses, colons, missing uid
    let unicodeLsof = [
        "p401\0cBackup App (Helper)\0",
        "f3\0ar\0tREG\0n/Volumes/📸 Photos Café 日本語/Project (2026): final.mov",
        "f4\0aw\0tREG\0n/Volumes/📸 Photos Café 日本語/draft.tmp",
        "fcwd\0a \0tDIR\0n/Volumes/📸 Photos Café 日本語",
        "p402\0cmy-cli\0u501\0",
        "f5\0ar\0tREG\0n",
    ].joined(separator: "\n").data(using: .utf8)!
    let parsedUnicode = parseLsofRecords(unicodeLsof)
    checkEqual("lsof parses Unicode and missing-uid processes", parsedUnicode.count, 2)
    checkEqual("lsof preserves spaces and parentheses in command", parsedUnicode[0].command, "Backup App (Helper)")
    check("lsof handles missing uid cleanly", parsedUnicode[0].uid == nil)
    checkEqual("lsof preserves emoji, CJK, accents, colons in path", parsedUnicode[0].handles[0].path, "/Volumes/📸 Photos Café 日本語/Project (2026): final.mov")
    check("lsof detects write handle alongside read handles", parsedUnicode[0].handles[1].accessMode == .write)
    check("lsof cwd with blank access mode is affirmatively non-writing", parsedUnicode[0].handles[2].isAffirmativelyNonWriting)
    checkEqual("lsof handles empty path field cleanly", parsedUnicode[1].handles[0].path, "")

    // 2. CLI `--` separator for hyphen-prefixed volume names + Unicode targets
    checkEqual("CLI --eject -- -Backup parses hyphenated volume name",
               parseCLIArguments(["CastOff", "--eject", "--", "-Backup", "--dry-run"]),
               .success(.eject(target: "-Backup", expectIdentity: nil, ejectOnly: false, options: EjectOptions(dryRun: true), wait: false, waitTimeout: 300.0, json: false)))
    checkEqual("CLI --inspect -- -Scratch --json parses hyphenated volume name",
               parseCLIArguments(["CastOff", "--inspect", "--", "-Scratch", "--json"]),
               .success(.inspect(target: "-Scratch", json: true)))
    checkEqual("CLI --eject Unicode volume with spaces parses cleanly",
               parseCLIArguments(["CastOff", "--eject", "📸 Photos Café"]),
               .success(.eject(target: "📸 Photos Café", expectIdentity: nil, ejectOnly: false, options: EjectOptions(), wait: false, waitTimeout: 300.0, json: false)))

    // 3. Target resolution with Unicode, spaces, trailing slash, and hyphen-prefixed volume names
    let hyphenDrive = makeDrive(bsd: "disk9", volName: "-Backup", volPath: "/Volumes/-Backup", mediaUUID: "M-HYP", volUUID: "V-HYP")
    let emojiDrive = makeDrive(bsd: "disk10", volName: "📸 Photos Café", volPath: "/Volumes/📸 Photos Café", mediaUUID: "M-UNI", volUUID: "V-UNI")
    if case .matched(let d) = resolveTarget("-Backup", in: [hyphenDrive, emojiDrive]) {
        checkEqual("resolveTarget matches hyphen-prefixed volume name", d.id, "disk9")
    } else {
        check("resolveTarget matches hyphen-prefixed volume name", false)
    }
    if case .matched(let d) = resolveTarget("/Volumes/📸 Photos Café/", in: [hyphenDrive, emojiDrive]) {
        checkEqual("resolveTarget matches Unicode mount path with trailing slash", d.id, "disk10")
    } else {
        check("resolveTarget matches Unicode mount path with trailing slash", false)
    }

    // 4. Volume equality/hash invariance when free space changes (critical for EjectEngine safety checks!)
    let v1 = Volume(
        name: "WorkSSD", path: "/Volumes/WorkSSD", bsdName: "disk4s1",
        volumeUUID: "UUID-1", fsidVal0: 10, fsidVal1: 20,
        totalCapacityBytes: 2_000_000_000_000, availableCapacityBytes: 500_000_000_000
    )
    let v2 = Volume(
        name: "WorkSSD", path: "/Volumes/WorkSSD", bsdName: "disk4s1",
        volumeUUID: "UUID-1", fsidVal0: 10, fsidVal1: 20,
        totalCapacityBytes: 2_000_000_000_000, availableCapacityBytes: 499_990_000_000
    )
    let vDifferentUUID = Volume(
        name: "WorkSSD", path: "/Volumes/WorkSSD", bsdName: "disk4s1",
        volumeUUID: "UUID-2", fsidVal0: 10, fsidVal1: 20,
        totalCapacityBytes: 2_000_000_000_000, availableCapacityBytes: 500_000_000_000
    )
    check("Volume equality ignores fluctuating availableCapacityBytes", v1 == v2 && v1.hashValue == v2.hashValue)
    check("Volume equality still detects volumeUUID change", v1 != vDifferentUUID)

    // 5. Backwards-compatible decoding of v0.2.0 Volume JSON (no capacity fields)
    let legacyVolumeJSON = """
    {"name":"OldBackup","path":"/Volumes/OldBackup","bsdName":"disk5s2","volumeUUID":"VOL-OLD","fsidVal0":1,"fsidVal1":2}
    """.data(using: .utf8)!
    let decodedLegacy = try? JSONDecoder().decode(Volume.self, from: legacyVolumeJSON)
    check("legacy v0.2.0 Volume JSON decodes cleanly with nil capacity",
          decodedLegacy != nil && decodedLegacy?.name == "OldBackup" && decodedLegacy?.totalCapacityBytes == nil && decodedLegacy?.availableCapacityBytes == nil)

    // 6. Media symbols & storage summary / menu subtitle formatting
    let idPhys = DriveIdentity(bsdName: "disk4", devicePath: "IO:/usb/4", mediaUUID: "M4", appearanceTime: 100.0, volumeUUIDs: ["UUID-1"])
    let usbDrive = Drive(id: "disk4", identity: idPhys, volumes: [v1], mediaName: "Samsung T7", protocolName: "USB", topology: .singleStore)
    checkEqual("USB physical drive uses externaldrive.fill", usbDrive.menuSymbolName, "externaldrive.fill")
    check("USB drive subtitle includes free space and protocol",
          usbDrive.menuSubtitle?.contains("free of") == true && usbDrive.menuSubtitle?.contains("USB") == true)

    let sdDrive = Drive(id: "disk5", identity: idPhys, volumes: [v1], mediaName: "SDXC", protocolName: "Secure Digital", topology: .singleStore)
    checkEqual("SD card uses sdcard.fill", sdDrive.menuSymbolName, "sdcard.fill")

    let dmgDrive = Drive(id: "disk6", identity: idPhys, volumes: [v1], mediaName: "Install.dmg", protocolName: "Disk Image", topology: .singleStore)
    checkEqual("Disk image uses opticaldiscdrive.fill", dmgDrive.menuSymbolName, "opticaldiscdrive.fill")
    check("Disk image subtitle labels Disk Image", dmgDrive.menuSubtitle?.contains("Disk Image") == true)

    let multiDrive = Drive(id: "disk7", identity: idPhys, volumes: [v1], mediaName: "RAID", protocolName: "Thunderbolt", topology: .multiStore)
    checkEqual("Multi-store container uses badge exclamation icon", multiDrive.menuSymbolName, "externaldrive.fill.badge.exclamationmark")
    check("Multi-store subtitle notes multi-disk container", multiDrive.menuSubtitle?.contains("Multi-disk container") == true)

    // Shared APFS container (two volumes reporting identical container total) does not double-count total
    let apfsA = Volume(name: "Data", path: "/Volumes/Data", bsdName: "disk8s1", volumeUUID: "A", fsidVal0: 1, fsidVal1: 1, totalCapacityBytes: 1_000_000_000_000, availableCapacityBytes: 400_000_000_000)
    let apfsB = Volume(name: "Archive", path: "/Volumes/Archive", bsdName: "disk8s2", volumeUUID: "B", fsidVal0: 1, fsidVal1: 2, totalCapacityBytes: 1_000_000_000_000, availableCapacityBytes: 400_000_000_000)
    let apfsDrive = Drive(id: "disk8", identity: idPhys, volumes: [apfsA, apfsB], mediaName: "NVMe", protocolName: "Thunderbolt", topology: .singleStore)
    check("Multi-volume APFS drive reports 2 volumes and single container total (1 TB, not 2 TB)",
          apfsDrive.menuSubtitle?.contains("2 volumes") == true
          && apfsDrive.storageSummary?.contains("1 TB") == true
          && apfsDrive.storageSummary?.contains("2 TB") == false)

    // 7. Login shell (-zsh) & Finder close-windows script boundary normalization
    let loginShellInfo = makeInfo(pid: 777, path: "/bin/zsh", name: "-zsh", appleSigned: true)
    let loginShellHolder = classifyHolder(
        pid: 777, info: loginShellInfo, fallbackName: "-zsh", fallbackUID: 501,
        handles: [OpenFileHandle(fdType: "cwd", fileType: "DIR", accessMode: .none, path: "/Volumes/WorkSSD/repo")],
        source: .lsof, currentUID: 501
    )
    checkEqual("login shell (-zsh) classified as .shell", loginShellHolder.category, .shell)
    check("login shell guidance tells user to cd ~", loginShellHolder.guidance.contains("cd ~"))

    check("Finder close-windows script normalizes trailing slash before starts-with match",
          LiveProcessController.finderCloseWindowsScript.contains("does not end with \"/\"")
          && LiveProcessController.finderCloseWindowsScript.contains("starts with (volPath as text)"))

    // 8. AppInfo version fallback sanity
    check("AppInfo.version is non-empty", !AppInfo.version.isEmpty)
}

// MARK: - 11. External Photos Library & Consumer-First Apple Services Tests

func testExternalPhotosLibraryAppleServicesPolicyAndOrder() {
    let readHandle = OpenFileHandle(fdType: "4", fileType: "REG", accessMode: .read, path: "/Volumes/T7/Photos Library.photoslibrary/database/Photos.sqlite")
    let writeHandle = OpenFileHandle(fdType: "6", fileType: "REG", accessMode: .readWrite, path: "/Volumes/T7/Photos Library.photoslibrary/database/Photos.sqlite")

    let wallpaperPath = "/System/Library/ExtensionKit/Extensions/WallpaperImageExtension.appex/Contents/MacOS/WallpaperImageExtension"
    let widgetPath = "/System/Applications/Photos.app/Contents/PlugIns/PhotosReliveWidget.appex/Contents/MacOS/PhotosReliveWidget"
    let searchPath = "/System/Library/PrivateFrameworks/OmniSearch.framework/Versions/A/searchtoold"
    let siriPath = "/System/Applications/Siri AI.app/Contents/MacOS/Siri AI"
    let mediaPath = "/System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd"
    let cloudPath = "/System/Library/PrivateFrameworks/CloudPhotoLibrary.framework/Versions/A/Support/cloudphotod"
    let photoLibPath = "/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/Versions/A/Support/photolibraryd"

    // Read-only Apple media readers -> auto-stoppable stateless indexers; writing -> confirmable only
    let wpRO = classifyHolder(pid: 201, info: makeInfo(pid: 201, path: wallpaperPath, name: "WallpaperImageExtension"), fallbackName: "WallpaperImageExtension", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("read-only WallpaperImageExtension is auto-stoppable .appleStatelessIndexer", wpRO.category == .appleStatelessIndexer && wpRO.isAutoStoppable)

    let wpRW = classifyHolder(pid: 201, info: makeInfo(pid: 201, path: wallpaperPath, name: "WallpaperImageExtension"), fallbackName: "WallpaperImageExtension", fallbackUID: 501, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("writing WallpaperImageExtension degrades to confirmable .appleAnalysisService", wpRW.category == .appleAnalysisService && !wpRW.isAutoStoppable)

    let widgetRO = classifyHolder(pid: 202, info: makeInfo(pid: 202, path: widgetPath, name: "PhotosReliveWidget"), fallbackName: "PhotosReliveWidget", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("read-only PhotosReliveWidget under /System/Applications is auto-stoppable .appleStatelessIndexer", widgetRO.category == .appleStatelessIndexer && widgetRO.isAutoStoppable)

    let searchRO = classifyHolder(pid: 203, info: makeInfo(pid: 203, path: searchPath, name: "searchtoold"), fallbackName: "searchtoold", fallbackUID: 501, handles: [readHandle], source: .lsof, currentUID: 501)
    check("read-only searchtoold is auto-stoppable .appleStatelessIndexer", searchRO.category == .appleStatelessIndexer && searchRO.isAutoStoppable)

    // User-owned Apple-signed Siri AI, photolibraryd, cloudphotod -> confirmable .appleAnalysisService (NOT protectedDaemon, NOT auto-stoppable)
    let siri = classifyHolder(pid: 204, info: makeInfo(pid: 204, path: siriPath, name: "Siri AI"), fallbackName: "Siri AI", fallbackUID: 501, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("user-owned Apple-signed Siri AI is confirmable .appleAnalysisService", siri.category == .appleAnalysisService && !siri.isAutoStoppable)

    let pld = classifyHolder(pid: 205, info: makeInfo(pid: 205, path: photoLibPath, name: "photolibraryd"), fallbackName: "photolibraryd", fallbackUID: 501, handles: [writeHandle], source: .lsof, currentUID: 501)
    check("user-owned Apple-signed photolibraryd is confirmable .appleAnalysisService", pld.category == .appleAnalysisService && !pld.isAutoStoppable)

    // CLI alias --stop-apple-services
    if case .success(.eject(_, _, _, let opts, _, _, _)) = parseCLIArguments(["CastOff", "--eject", "disk6", "--stop-apple-services"]) {
        check("--stop-apple-services alias enables stopAnalysisServices", opts.stopAnalysisServices)
    } else {
        check("--stop-apple-services alias parses cleanly", false)
    }

    // Consumer-first teardown ordering in performEject(--stop-analysis):
    // Expect WallpaperImageExtension (auto-stop reader, 201) -> mediaanalysisd/Siri AI (204/206) -> cloudphotod (207) -> photolibraryd (205) LAST!
    let drive = makeDrive(bsd: "disk6", volName: "T7", volPath: "/Volumes/T7")
    let disk = MockDiskBackend()
    disk.drives = [drive]
    disk.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil),
    ]
    disk.ejectResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]

    let insp = MockProcessInspector()
    let scanSnapshot = LsofScanResult(
        processes: [
            RawLsofProcess(pid: 205, command: "photolibraryd", uid: 501, handles: [writeHandle]),
            RawLsofProcess(pid: 207, command: "cloudphotod", uid: 501, handles: [writeHandle]),
            RawLsofProcess(pid: 206, command: "mediaanalysisd", uid: 501, handles: [writeHandle]),
            RawLsofProcess(pid: 204, command: "Siri AI", uid: 501, handles: [writeHandle]),
            RawLsofProcess(pid: 201, command: "WallpaperImageExtension", uid: 501, handles: [readHandle]),
        ],
        completeness: .completeForCurrentUser,
        diagnostics: []
    )
    insp.scanHandler = { scanSnapshot }
    insp.processInfoByPID = [
        201: makeInfo(pid: 201, path: wallpaperPath, name: "WallpaperImageExtension"),
        204: makeInfo(pid: 204, path: siriPath, name: "Siri AI"),
        205: makeInfo(pid: 205, path: photoLibPath, name: "photolibraryd"),
        206: makeInfo(pid: 206, path: mediaPath, name: "mediaanalysisd"),
        207: makeInfo(pid: 207, path: cloudPath, name: "cloudphotod"),
    ]
    let ctrl = MockProcessController()
    let engine = EjectEngine(disk: disk, inspector: insp, controller: ctrl, clock: FakeClock())
    var opts = EjectOptions()
    opts.stopAnalysisServices = true
    let outcome = engine.performEject(drive, options: opts)
    if case .ejected = outcome {
        let pids = ctrl.terminatedPIDs
        checkEqual("performEject signaled all 5 Photos/Apple services exactly once", pids.count, 5)
        if pids.count == 5 {
            check("WallpaperImageExtension stopped BEFORE photolibraryd", pids.firstIndex(of: 201)! < pids.firstIndex(of: 205)!)
            check("Siri AI & mediaanalysisd stopped BEFORE cloudphotod",
                  pids.firstIndex(of: 204)! < pids.firstIndex(of: 207)!
                  && pids.firstIndex(of: 206)! < pids.firstIndex(of: 207)!)
            check("cloudphotod stopped BEFORE photolibraryd (photolibraryd is LAST)",
                  pids.firstIndex(of: 207)! < pids.firstIndex(of: 205)! && pids.last == 205)
        }
    } else {
        check("performEject with --stop-analysis ejects Photos drive", false)
    }

    // Consumer-first ordering in GUI remediateAndEject even when actions arrive reversed!
    let disk2 = MockDiskBackend()
    disk2.drives = [drive]
    disk2.unmountResults = [
        DiskOperationResult(succeeded: false, failureClass: .busy, details: "busy", dissenter: nil),
        DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil),
    ]
    disk2.ejectResults = [DiskOperationResult(succeeded: true, failureClass: nil, details: "", dissenter: nil)]
    let ctrl2 = MockProcessController()
    let engine2 = EjectEngine(disk: disk2, inspector: insp, controller: ctrl2, clock: FakeClock())
    let reversedActions: [ApprovedAction] = [
        .stopAnalysisServices(targets: [ApprovedProcessTarget(instanceID: ProcessInstanceID(pid: 205, startTimeSec: 10, startTimeUsec: 0, executablePath: photoLibPath), displayName: "photolibraryd", category: .appleAnalysisService, bundleIdentifier: nil)]),
        .stopAnalysisServices(targets: [ApprovedProcessTarget(instanceID: ProcessInstanceID(pid: 207, startTimeSec: 10, startTimeUsec: 0, executablePath: cloudPath), displayName: "cloudphotod", category: .appleAnalysisService, bundleIdentifier: nil)]),
        .stopAnalysisServices(targets: [ApprovedProcessTarget(instanceID: ProcessInstanceID(pid: 206, startTimeSec: 10, startTimeUsec: 0, executablePath: mediaPath), displayName: "mediaanalysisd", category: .appleAnalysisService, bundleIdentifier: nil)]),
        .stopAnalysisServices(targets: [ApprovedProcessTarget(instanceID: ProcessInstanceID(pid: 204, startTimeSec: 10, startTimeUsec: 0, executablePath: siriPath), displayName: "Siri AI", category: .appleAnalysisService, bundleIdentifier: nil)]),
    ]
    let outcome2 = engine2.remediateAndEject(drive, actions: reversedActions)
    if case .ejected = outcome2 {
        let pids = ctrl2.terminatedPIDs
        check("remediateAndEject reorders reversed actions to reader (201) -> consumers (204,206) -> cloudphotod (207) -> photolibraryd (205)",
              pids.count == 5 && pids.first == 201 && pids[3] == 207 && pids[4] == 205 && Set(pids[1...2]) == [204, 206])
    } else {
        check("remediateAndEject ejects after consumer-first teardown", false)
    }
}

// MARK: - Run All Unit Tests

@main
struct UnitTestRunner {
    static func main() {
        testLsofParser()
        testDissenterAndMixedErrorClassifier()
        testNestedImageAndTimeMachineParsers()
        testCLIParser()
        testClassificationAndSpoofRejection()
        testStrongIdentityAndReplacementAtBoundaries()
        testRound4RegressionGuards()
        testDryRunNeverReportsEjected()
        testUnmountOkEjectFailAndDisconnectAndNonBusy()
        testRemediationAppPlusPostQuitIndexerAndBoundedRetry()
        testRemediationRejectsStaleIdentityAndCategoryChangeAndGuards()
        testAutoStopNeverLoopsAndLiveControllerIdentitySafety()
        testPassiveWaitPeriodicProbeAndDeadlineAndPermanentError()
        testRefusesRootAndAmbiguousTargetsAndCancellation()
        testV1ReleaseEdgeCasesAndPresentationHelpers()
        testExternalPhotosLibraryAppleServicesPolicyAndOrder()

        print("\nUnit tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
