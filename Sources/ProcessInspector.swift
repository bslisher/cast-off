import AppKit
import Darwin
import Foundation
import Security

// MARK: - Strict Policy & Allowlists

enum ProcessPolicy {
    /// Verified Apple-signed, stateless, read-only indexing, thumbnailing, and media reader services
    /// under `/System/Library/` or `/System/Applications/` that macOS restarts automatically on demand
    /// and that hold no user work. Each verified PID instance is eligible for at most ONE automatic
    /// graceful `SIGTERM` (only when all handles on the drive are read-only and owned by the current user).
    static let autoStopStatelessPaths: Set<String> = [
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker",
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mdworker_shared",
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/corespotlightd",
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/managedcorespotlightd",
        "/System/Library/Frameworks/QuickLook.framework/Versions/A/XPCServices/QuickLookSatellite.xpc/Contents/MacOS/QuickLookSatellite",
        "/System/Library/Frameworks/QuickLookThumbnailing.framework/Support/com.apple.quicklook.ThumbnailsAgent",
        "/System/Library/Frameworks/QuickLook.framework/Versions/A/Resources/quicklookd.app/Contents/MacOS/quicklookd",
        "/System/Library/CoreServices/iconservicesagent",
        "/System/Library/PrivateFrameworks/OmniSearch.framework/Versions/A/searchtoold",
        "/System/Library/ExtensionKit/Extensions/WallpaperImageExtension.appex/Contents/MacOS/WallpaperImageExtension",
        "/System/Applications/Photos.app/Contents/PlugIns/PhotosReliveWidget.appex/Contents/MacOS/PhotosReliveWidget",
    ]

    /// Verified Apple-signed user analysis/preview services under `/System/Library/`.
    /// Never auto-stopped silently; offered as an explicit user-confirmed graceful `SIGTERM`.
    static let confirmableAnalysisPaths: Set<String> = [
        "/System/Library/PrivateFrameworks/PhotoAnalysis.framework/Versions/A/Support/photoanalysisd",
        "/System/Library/PrivateFrameworks/MediaAnalysis.framework/Versions/A/mediaanalysisd",
        "/System/Library/Frameworks/QuickLookUI.framework/Versions/A/XPCServices/QuickLookUIService.xpc/Contents/MacOS/QuickLookUIService",
    ]

    /// User-owned Apple Photos library & iCloud Photos daemons.
    /// Never auto-stopped silently; offered as explicit user-confirmed graceful `SIGTERM`
    /// and ordered LAST in consumer-first teardown (`cloudphotod` before `photolibraryd`)
    /// so coupled XPC consumers do not respawn them before unmount.
    static let confirmablePhotosDaemonPaths: Set<String> = [
        "/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/Versions/A/Support/photolibraryd",
        "/System/Library/PrivateFrameworks/CloudPhotoLibrary.framework/Versions/A/Support/cloudphotod",
    ]

    static let spotlightDaemonPaths: Set<String> = [
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds",
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/Metadata.framework/Versions/A/Support/mds_stores",
    ]

    static let timeMachinePaths: Set<String> = [
        "/System/Library/CoreServices/TimeMachine/backupd",
        "/System/Library/CoreServices/TimeMachine/backupd-helper",
    ]

    static let finderCopyPaths: Set<String> = [
        "/System/Library/PrivateFrameworks/DesktopServicesPriv.framework/Versions/A/Resources/DesktopServicesHelper",
    ]

    static let protectedAppleDaemonPaths: Set<String> = [
        "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd",
        "/System/Library/PrivateFrameworks/GenerationalStorage.framework/Versions/A/Support/revisiond",
    ]

    /// Returns teardown priority for confirmable Apple background services so XPC consumers
    /// exit BEFORE the Photos library daemons they talk to (`launchd` won't respawn `photolibraryd`).
    /// Lower value = stopped earlier.
    static func appleServiceStopPriority(executablePath: String?, processName: String) -> Int {
        if executablePath == "/System/Library/PrivateFrameworks/PhotoLibraryServices.framework/Versions/A/Support/photolibraryd"
            || processName == "photolibraryd"
        {
            return 2
        }
        if executablePath == "/System/Library/PrivateFrameworks/CloudPhotoLibrary.framework/Versions/A/Support/cloudphotod"
            || processName == "cloudphotod"
        {
            return 1
        }
        return 0
    }

    static let shellNames: Set<String> = [
        "sh", "bash", "zsh", "fish", "tcsh", "csh", "ksh", "dash", "nu", "pwsh", "elvish", "xonsh",
    ]
}

// MARK: - Protocols (for deterministic testing)

struct LiveProcessInfo: Equatable {
    let pid: pid_t
    let uid: uid_t?
    let ppid: pid_t?
    let startTimeSec: Int64?
    let startTimeUsec: Int32?
    let executablePath: String?
    let processName: String
    let isAppleSigned: Bool
    let runningAppName: String?
    let runningAppBundleID: String?
    let isRegularGUIApp: Bool
    let isQuitEligibleApp: Bool
    let owningAppPID: pid_t?
    let owningAppName: String?
    let owningAppBundleID: String?
    let owningAppInstanceID: ProcessInstanceID?
}

struct LsofScanResult: Equatable {
    let processes: [RawLsofProcess]
    let completeness: ScanCompleteness
    let diagnostics: [String]
}

enum HoldProbeResult: Equatable {
    case holding(handles: [OpenFileHandle])
    case notHolding
    case failed(String)
}

struct NestedImageScanResult: Equatable {
    let images: [NestedDiskImage]
    let complete: Bool
    let diagnostic: String?
}

protocol ProcessInspecting {
    func currentUID() -> uid_t
    func currentEUID() -> uid_t
    func scanOpenFiles(onVolumePaths paths: [String], isCancelled: () -> Bool) -> LsofScanResult
    func inspectProcess(pid: pid_t, fallbackName: String?) -> LiveProcessInfo?
    func probeProcessHold(pid: pid_t, volumePaths: [String], isCancelled: () -> Bool) -> HoldProbeResult
    func findNestedDiskImages(volumes: [Volume], isCancelled: () -> Bool) -> NestedImageScanResult
    func queryTimeMachineState(volumePaths: [String], isCancelled: () -> Bool) -> TimeMachineState
}

protocol ProcessControlling {
    /// Sends graceful `SIGTERM` to a verified process instance after checking its current hold,
    /// verifying the target drive attachment/inventory did not change during the hold probe,
    /// arming `kqueue`, re-verifying start time + path (+ signing if required), and polling `kqueue`
    /// immediately before signaling.
    func gracefullyTerminateProcess(
        holder: Holder,
        expectedInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        requireAppleSignedAllowlist: Bool,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult

    /// Sends standard macOS Quit (`NSRunningApplication.terminate()`) to a verified GUI/menu-bar app
    /// and waits cleanly for exit without ever force-quitting.
    func gracefullyQuitGUIApp(
        holder: Holder,
        expectedAppInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult

    /// Closes Finder windows pointing to any of the given volume paths via AppleScript.
    func closeFinderWindows(onVolumePaths paths: [String], isCancelled: () -> Bool) -> (closed: Bool, error: String?)

    /// Stops the active Time Machine backup session via `tmutil stopbackup` and waits cleanly.
    func stopTimeMachineBackup(timeout: TimeInterval, isCancelled: () -> Bool) -> (stopped: Bool, error: String?)
}

// MARK: - Classification Logic (Pure, unit-testable)

func classifyHolder(
    pid: pid_t,
    info: LiveProcessInfo?,
    fallbackName: String,
    fallbackUID: uid_t?,
    handles: [OpenFileHandle],
    source: EvidenceSource,
    currentUID: uid_t
) -> Holder {
    let uid = info?.uid ?? fallbackUID
    let exePath = info?.executablePath
    let processName = info?.processName.isEmpty == false ? info!.processName : fallbackName
    let isAppleSigned = info?.isAppleSigned ?? false

    let instanceID: ProcessInstanceID?
    if let sec = info?.startTimeSec, let usec = info?.startTimeUsec, let path = exePath {
        instanceID = ProcessInstanceID(pid: pid, startTimeSec: sec, startTimeUsec: usec, executablePath: path)
    } else {
        instanceID = nil
    }

    let isOwnedByCurrentUser = (uid == currentUID) && (currentUID != 0)
    let isSystemPath = exePath?.hasPrefix("/System/Library/") == true
    let isAppleAllowlistPath = isSystemPath || (exePath?.hasPrefix("/System/Applications/") == true)

    // 1. Spotlight system daemons (mds, mds_stores)
    if let path = exePath, ProcessPolicy.spotlightDaemonPaths.contains(path)
        || processName == "mds" || processName == "mds_stores"
    {
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "Spotlight (\(processName))",
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .spotlightDaemon, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "Spotlight is indexing this drive. Wait for it to finish or exclude the drive in Spotlight Settings."
        )
    }

    // 2. Time Machine daemons (backupd, backupd-helper)
    if let path = exePath, ProcessPolicy.timeMachinePaths.contains(path)
        || processName == "backupd" || processName == "backupd-helper"
    {
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "Time Machine (\(processName))",
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .timeMachine, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "Time Machine is backing up to this drive. Let it finish or stop the current backup cleanly."
        )
    }

    // 3. Finder file copy helper (DesktopServicesHelper)
    if let path = exePath, ProcessPolicy.finderCopyPaths.contains(path)
        || processName == "DesktopServicesHelper"
    {
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "Finder Copy (\(processName))",
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .finderCopy, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "A Finder file copy or move is in progress. Let it finish or cancel it in Finder."
        )
    }

    // 4. Strictly protected core Apple filesystem daemons (fseventsd, revisiond)
    if (exePath.map { ProcessPolicy.protectedAppleDaemonPaths.contains($0) } == true)
        || processName == "fseventsd" || processName == "revisiond"
    {
        let guidance: String
        if processName == "fseventsd" {
            guidance = "macOS is flushing filesystem event logs. Wait a moment and retry."
        } else {
            guidance = "macOS system service (\(processName)) is using this drive. Wait for it to finish."
        }
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: processName,
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .protectedDaemon, source: source,
            isAppleSigned: isAppleSigned, handles: handles, guidance: guidance
        )
    }

    // 4b. User-owned Apple Photos library & iCloud Photos daemons (confirmable, never auto-stopped)
    if (exePath.map { ProcessPolicy.confirmablePhotosDaemonPaths.contains($0) } == true)
        || processName == "photolibraryd" || processName == "cloudphotod"
    {
        if isOwnedByCurrentUser, isAppleSigned, isSystemPath {
            let guidance = processName == "cloudphotod"
                ? "iCloud Photos sync (cloudphotod) is holding this drive. Can be asked to quit cleanly (SIGTERM) on confirmation; sync pauses until reconnected."
                : "Photos library service (photolibraryd) is holding this drive. Can be asked to quit cleanly (SIGTERM) on confirmation; resumes when reconnected."
            return Holder(
                pid: pid, uid: uid, processName: processName, displayName: processName,
                executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
                owningAppInstanceID: nil, instanceID: instanceID, category: .appleAnalysisService, source: source,
                isAppleSigned: true, handles: handles, guidance: guidance
            )
        }
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: processName,
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .protectedDaemon, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "macOS Photos daemon (\(processName)) is using this drive. Wait for it to finish."
        )
    }

    // 5. Verified Apple-signed stateless indexers/thumbnailers/readers (strict path + anchor apple + current user + verified non-writing handles)
    if isOwnedByCurrentUser, isAppleAllowlistPath, isAppleSigned,
       let path = exePath, ProcessPolicy.autoStopStatelessPaths.contains(path)
    {
        let verifiedReadOnly = !handles.isEmpty && handles.allSatisfy(\.isAffirmativelyNonWriting)
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: processName,
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID,
            category: verifiedReadOnly ? .appleStatelessIndexer : .appleAnalysisService,
            source: source, isAppleSigned: true, handles: handles,
            guidance: verifiedReadOnly
                ? "Apple background indexing/thumbnail/media reader service; safe to ask to quit nicely."
                : "Apple background service (\(processName)) has unverified or write handles on this drive."
        )
    }

    // 6. Verified Apple-signed analysis/preview services (user confirmation required)
    if isOwnedByCurrentUser, isSystemPath, isAppleSigned,
       let path = exePath, ProcessPolicy.confirmableAnalysisPaths.contains(path)
    {
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: processName,
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .appleAnalysisService, source: source,
            isAppleSigned: true, handles: handles,
            guidance: "Apple background analysis/preview service. Can be asked to quit nicely on confirmation; work resumes later."
        )
    }

    // 7. Shells (checked BEFORE GUI helper attribution so a shell is NEVER blamed on Terminal/IDE)
    let lowerName = processName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    if ProcessPolicy.shellNames.contains(lowerName) {
        let cwdPath = handles.first(where: \.isCurrentDirectory)?.path
        let guidance: String
        if let cwd = cwdPath, !cwd.isEmpty {
            guidance = "Shell \(processName) (PID \(pid)) has its current folder at \(cwd). Run `cd ~` in that terminal."
        } else {
            guidance = "Shell \(processName) (PID \(pid)) is using this drive. Run `cd ~` or close that shell session."
        }
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "\(processName) (shell)",
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .shell, source: source,
            isAppleSigned: isAppleSigned, handles: handles, guidance: guidance
        )
    }

    // 8. Finder itself
    if info?.runningAppBundleID == "com.apple.finder" || info?.owningAppBundleID == "com.apple.finder" {
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "Finder",
            executablePath: exePath, bundleIdentifier: "com.apple.finder",
            owningAppPID: info?.owningAppPID ?? pid, owningAppName: "Finder",
            owningAppInstanceID: info?.owningAppInstanceID ?? instanceID,
            instanceID: instanceID, category: .finder, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "Finder has a window or preview open on this drive. Close the window or navigate away."
        )
    }

    // 9. Quit-eligible GUI & menu-bar/accessory user applications (direct or bundle-verified helper)
    let isAppleSystemServicePath = exePath.map {
        $0.hasPrefix("/System/Library/")
            || $0.hasPrefix("/System/Applications/")
            || $0.hasPrefix("/usr/libexec/")
            || $0.hasPrefix("/usr/sbin/")
    } ?? false

    if isOwnedByCurrentUser {
        if let bundleID = info?.runningAppBundleID,
           bundleID != AppInfo.bundleIdentifier,
           (info?.isRegularGUIApp == true || (info?.isQuitEligibleApp == true && !(isAppleSigned && isAppleSystemServicePath)))
        {
            let appName = info?.runningAppName ?? processName
            return Holder(
                pid: pid, uid: uid, processName: processName, displayName: appName,
                executablePath: exePath, bundleIdentifier: bundleID,
                owningAppPID: pid, owningAppName: appName,
                owningAppInstanceID: instanceID,
                instanceID: instanceID, category: .guiApp, source: source,
                isAppleSigned: isAppleSigned, handles: handles,
                guidance: "Quit \(appName) normally (unsaved documents will prompt to save)."
            )
        }
        if let ownerPID = info?.owningAppPID,
           let ownerBundle = info?.owningAppBundleID,
           ownerBundle != AppInfo.bundleIdentifier,
           ownerBundle != "com.apple.finder"
        {
            let appName = info?.owningAppName ?? processName
            return Holder(
                pid: pid, uid: uid, processName: processName, displayName: appName,
                executablePath: exePath, bundleIdentifier: ownerBundle,
                owningAppPID: ownerPID, owningAppName: appName,
                owningAppInstanceID: info?.owningAppInstanceID,
                instanceID: instanceID, category: .guiApp, source: source,
                isAppleSigned: isAppleSigned, handles: handles,
                guidance: "Helper (\(processName)) belongs to \(appName). Quit \(appName) normally."
            )
        }
    }

    // 10. Non-user / root / unknown-owner processes -> protected
    if !isOwnedByCurrentUser {
        let ownerLabel = uid == 0 ? "root" : (uid.map { "uid \($0)" } ?? "another user")
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: "\(processName) (\(ownerLabel))",
            executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
            owningAppInstanceID: nil, instanceID: instanceID, category: .protectedDaemon, source: source,
            isAppleSigned: isAppleSigned, handles: handles,
            guidance: "Owned by \(ownerLabel). Wait for it to finish before ejecting."
        )
    }

    // 10b. Other user-owned Apple-signed macOS background services/extensions (e.g. Siri AI, widgets).
    // Never auto-stopped silently; offered as explicit user-confirmed graceful SIGTERM so new
    // macOS extensions holding external libraries don't permanently block ejection.
    if isAppleSigned && isAppleSystemServicePath {
        let hasWrites = handles.contains { $0.accessMode.isWriting }
        let guidance = hasWrites
            ? "macOS background service (\(processName)) has open write handles on this drive. Can be asked to quit cleanly (SIGTERM) on confirmation."
            : "macOS background service (\(processName)) is using this drive. Can be asked to quit cleanly (SIGTERM) on confirmation."
        return Holder(
            pid: pid, uid: uid, processName: processName, displayName: processName,
            executablePath: exePath, bundleIdentifier: info?.runningAppBundleID,
            owningAppPID: nil, owningAppName: nil, owningAppInstanceID: nil,
            instanceID: instanceID, category: .appleAnalysisService, source: source,
            isAppleSigned: true, handles: handles,
            guidance: guidance
        )
    }

    // 11. Other user-owned CLI / background process (never auto-stopped; confirmable)
    let hasWrites = handles.contains { $0.accessMode.isWriting }
    let guidance = hasWrites
        ? "Process \(processName) (PID \(pid)) has files open for writing. Let it finish or stop it cleanly."
        : "Process \(processName) (PID \(pid)) is holding files on this drive. Can be asked to quit nicely (SIGTERM) on confirmation."
    return Holder(
        pid: pid, uid: uid, processName: processName, displayName: processName,
        executablePath: exePath, bundleIdentifier: nil, owningAppPID: nil, owningAppName: nil,
        owningAppInstanceID: nil, instanceID: instanceID, category: .cliProcess, source: source,
        isAppleSigned: isAppleSigned, handles: handles, guidance: guidance
    )
}

// MARK: - Live macOS Process Inspector & Controller

final class LiveProcessInspector: ProcessInspecting {
    private let identityResolver: ((String) -> DriveIdentity?)?

    init(identityResolver: ((String) -> DriveIdentity?)? = nil) {
        self.identityResolver = identityResolver
    }

    func currentUID() -> uid_t { getuid() }
    func currentEUID() -> uid_t { geteuid() }

    func scanOpenFiles(onVolumePaths paths: [String], isCancelled: () -> Bool) -> LsofScanResult {
        guard !paths.isEmpty else {
            return LsofScanResult(processes: [], completeness: .completeForCurrentUser, diagnostics: [])
        }

        var merged: [pid_t: RawLsofProcess] = [:]
        var order: [pid_t] = []
        var diagnostics: [String] = []
        var anyTimedOut = false
        var anyFailed = false
        var anyIncomplete = false
        var anySuccessOrEmpty = false

        for path in paths {
            if isCancelled() {
                return LsofScanResult(processes: [], completeness: .partial, diagnostics: ["Scan cancelled"])
            }
            let res = runSubprocess(
                "/usr/sbin/lsof",
                ["-n", "-P", "-w", "+c", "0", "-F", "pcufatn0", "--", path],
                timeout: 8.0,
                isCancelled: isCancelled
            )

            if res.cancelled {
                return LsofScanResult(processes: [], completeness: .partial, diagnostics: ["Scan cancelled"])
            }
            if res.timedOut {
                anyTimedOut = true
                diagnostics.append("lsof timed out scanning \(path)")
                continue
            }
            if res.outputIncomplete {
                anyIncomplete = true
                diagnostics.append("lsof output pipe drain timed out scanning \(path)")
            }
            if let err = res.launchError {
                anyFailed = true
                diagnostics.append("Failed to run lsof: \(err)")
                continue
            }

            let stderrTrimmed = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stderrTrimmed.isEmpty {
                diagnostics.append(stderrTrimmed)
            }

            if res.status == 0 || (res.status == 1 && stderrTrimmed.isEmpty) {
                anySuccessOrEmpty = true
            } else {
                anyFailed = true
            }

            let parsed = parseLsofRecords(res.stdout)
            for proc in parsed {
                if proc.pid == getpid() { continue }
                if var existing = merged[proc.pid] {
                    for h in proc.handles where !existing.handles.contains(h) {
                        existing.handles.append(h)
                    }
                    merged[proc.pid] = existing
                } else {
                    merged[proc.pid] = proc
                    order.append(proc.pid)
                }
            }
        }

        let completeness: ScanCompleteness
        if anyTimedOut {
            completeness = anySuccessOrEmpty ? .partial : .timedOut
        } else if anyFailed {
            completeness = anySuccessOrEmpty ? .partial : .failed
        } else if anyIncomplete {
            completeness = .partial
        } else {
            completeness = .completeForCurrentUser
        }

        let sorted = order.compactMap { merged[$0] }.sorted { $0.pid < $1.pid }
        return LsofScanResult(processes: sorted, completeness: completeness, diagnostics: diagnostics)
    }

    func inspectProcess(pid: pid_t, fallbackName: String?) -> LiveProcessInfo? {
        guard pid > 0 else { return nil }

        var uid: uid_t?
        var ppid: pid_t?
        var startSec: Int64?
        var startUsec: Int32?
        var commName: String?

        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        if sysctl(&mib, UInt32(mib.count), &kinfo, &size, nil, 0) == 0 && size > 0 {
            uid = kinfo.kp_eproc.e_ucred.cr_uid
            ppid = kinfo.kp_eproc.e_ppid
            startSec = Int64(kinfo.kp_proc.p_starttime.tv_sec)
            startUsec = Int32(kinfo.kp_proc.p_starttime.tv_usec)
            commName = withUnsafePointer(to: kinfo.kp_proc.p_comm) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { cStr in
                    String(cString: cStr)
                }
            }
        }

        var bsd = proc_bsdinfo()
        let bsdSize = Int32(MemoryLayout<proc_bsdinfo>.size)
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsd, bsdSize) == bsdSize {
            uid = bsd.pbi_uid
            ppid = pid_t(bsd.pbi_ppid)
            startSec = Int64(bsd.pbi_start_tvsec)
            startUsec = Int32(bsd.pbi_start_tvusec)
        }

        var pathBuf = [CChar](repeating: 0, count: 4096)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let exePath: String? = pathLen > 0 ? String(cString: pathBuf) : nil

        if uid == nil && exePath == nil {
            return nil
        }

        let name: String
        if let path = exePath, !path.isEmpty {
            name = URL(fileURLWithPath: path).lastPathComponent
        } else if let comm = commName, !comm.isEmpty {
            name = comm
        } else {
            name = fallbackName ?? "PID \(pid)"
        }

        let appleSigned = verifyAppleSigned(pid: pid)

        let directApp = NSRunningApplication(processIdentifier: pid)
        let isRegular = directApp?.activationPolicy == .regular
        let isAccessory = directApp?.activationPolicy == .accessory
        let directAppName = directApp?.localizedName
        let directBundleID = directApp?.bundleIdentifier
        let isQuitEligible = (isRegular || isAccessory) && directBundleID != nil

        var ownerPID: pid_t?
        var ownerName: String?
        var ownerBundleID: String?
        var ownerInstanceID: ProcessInstanceID?

        if !isQuitEligible, let childPath = exePath, let startParent = ppid {
            let stdChildPath = URL(fileURLWithPath: childPath).standardizedFileURL.path
            var cursor = startParent
            var depth = 0
            while cursor > 1 && depth < 8 {
                if let parentApp = NSRunningApplication(processIdentifier: cursor),
                   (parentApp.activationPolicy == .regular || parentApp.activationPolicy == .accessory),
                   let bundleURL = parentApp.bundleURL
                {
                    let bundlePrefix = normalizeDirectoryPrefix(bundleURL.path)
                    if stdChildPath.hasPrefix(bundlePrefix) {
                        ownerPID = cursor
                        ownerName = parentApp.localizedName
                        ownerBundleID = parentApp.bundleIdentifier
                        ownerInstanceID = readProcessInstanceID(pid: cursor)
                    }
                    break
                }
                guard let nextParent = parentPID(of: cursor), nextParent != cursor else { break }
                cursor = nextParent
                depth += 1
            }
        }

        return LiveProcessInfo(
            pid: pid,
            uid: uid,
            ppid: ppid,
            startTimeSec: startSec,
            startTimeUsec: startUsec,
            executablePath: exePath,
            processName: name,
            isAppleSigned: appleSigned,
            runningAppName: directAppName,
            runningAppBundleID: directBundleID,
            isRegularGUIApp: isRegular,
            isQuitEligibleApp: isQuitEligible,
            owningAppPID: ownerPID,
            owningAppName: ownerName,
            owningAppBundleID: ownerBundleID,
            owningAppInstanceID: ownerInstanceID
        )
    }

    func probeProcessHold(pid: pid_t, volumePaths: [String], isCancelled: () -> Bool) -> HoldProbeResult {
        guard !volumePaths.isEmpty else { return .notHolding }
        var handles: [OpenFileHandle] = []

        // Fail closed across ALL volumes on the drive: if any volume probe fails, times out,
        // or returns incomplete output, never return `.holding` from another volume alone
        // (because a write handle on the failed volume cannot be ruled out).
        for path in volumePaths {
            if isCancelled() { return .failed("Cancelled") }
            let res = runSubprocess(
                "/usr/sbin/lsof",
                ["-n", "-P", "-w", "-a", "-p", String(pid), "-F", "pcufatn0", "--", path],
                timeout: 4.0,
                isCancelled: isCancelled
            )
            if res.cancelled { return .failed("Cancelled") }
            if res.timedOut {
                return .failed("lsof timed out verifying hold on \(path)")
            }
            if res.outputIncomplete {
                return .failed("lsof output incomplete verifying hold on \(path)")
            }
            if let err = res.launchError {
                return .failed(err)
            }
            let stderrTrimmed = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            if res.status == 0 || (res.status == 1 && stderrTrimmed.isEmpty) {
                for proc in parseLsofRecords(res.stdout) where proc.pid == pid {
                    for h in proc.handles where !handles.contains(h) {
                        handles.append(h)
                    }
                }
            } else {
                return .failed(stderrTrimmed.isEmpty ? "lsof exited \(res.status) on \(path)" : stderrTrimmed)
            }
        }

        return handles.isEmpty ? .notHolding : .holding(handles: handles)
    }

    func findNestedDiskImages(volumes: [Volume], isCancelled: () -> Bool) -> NestedImageScanResult {
        let volumePaths = volumes.map(\.path)
        let allowedFSIDs = Set(volumes.map { "\($0.fsidVal0):\($0.fsidVal1)" })
        let verifyFSID: (String) -> Bool = { filePath in
            var st = statfs()
            guard statfs(filePath, &st) == 0 else { return false }
            return allowedFSIDs.contains("\(st.f_fsid.val.0):\(st.f_fsid.val.1)")
        }

        let res = runSubprocess("/usr/bin/hdiutil", ["info", "-plist"], timeout: 6.0, isCancelled: isCancelled)
        if res.cancelled {
            return NestedImageScanResult(images: [], complete: false, diagnostic: "Nested image scan cancelled")
        }
        if res.timedOut || res.outputIncomplete || res.status != 0 {
            let reason = res.timedOut ? "hdiutil info timed out" : "hdiutil info failed (exit \(res.status))"
            return NestedImageScanResult(images: [], complete: false, diagnostic: reason)
        }
        let firstPass: [NestedDiskImage]
        switch parseNestedDiskImages(
            fromHdiutilPlist: res.stdout,
            volumePaths: volumePaths,
            resolveIdentity: identityResolver,
            verifyBackingFSID: verifyFSID
        ) {
        case .failure(let err):
            return NestedImageScanResult(images: [], complete: false, diagnostic: "Malformed hdiutil output (\(err))")
        case .success(let list):
            firstPass = list
        }

        if firstPass.isEmpty {
            return NestedImageScanResult(images: [], complete: true, diagnostic: nil)
        }

        let confirm = runSubprocess("/usr/bin/hdiutil", ["info", "-plist"], timeout: 6.0, isCancelled: isCancelled)
        guard confirm.status == 0, !confirm.timedOut, !confirm.cancelled, !confirm.outputIncomplete,
              case .success(let confirmPass) = parseNestedDiskImages(
                fromHdiutilPlist: confirm.stdout,
                volumePaths: volumePaths,
                resolveIdentity: nil,
                verifyBackingFSID: verifyFSID
              )
        else {
            let preserved = firstPass.map {
                NestedDiskImage(imagePath: $0.imagePath, attachedWholeDiskBSD: $0.attachedWholeDiskBSD, attachedIdentity: nil, mountPoints: $0.mountPoints)
            }
            return NestedImageScanResult(images: preserved, complete: false, diagnostic: "Could not confirm nested image attachment")
        }

        let confirmedPairs = Set(confirmPass.map { "\($0.imagePath)|\($0.attachedWholeDiskBSD)" })
        var allVerified = true
        let results: [NestedDiskImage] = firstPass.map { img in
            let confirmed = img.attachedIdentity?.hasStrongIdentity == true
                && confirmedPairs.contains("\(img.imagePath)|\(img.attachedWholeDiskBSD)")
            if confirmed {
                return img
            }
            allVerified = false
            return NestedDiskImage(imagePath: img.imagePath, attachedWholeDiskBSD: img.attachedWholeDiskBSD, attachedIdentity: nil, mountPoints: img.mountPoints)
        }
        return NestedImageScanResult(
            images: results,
            complete: allVerified,
            diagnostic: allVerified ? nil : "One or more nested disk images could not be verified"
        )
    }

    func queryTimeMachineState(volumePaths: [String], isCancelled: () -> Bool) -> TimeMachineState {
        // Query destination metadata FIRST, then live session status SECOND so status is freshest!
        let destRes = runSubprocess("/usr/bin/tmutil", ["destinationinfo", "-X"], timeout: 5.0, isCancelled: isCancelled)
        let statusRes = runSubprocess("/usr/bin/tmutil", ["status", "-X"], timeout: 5.0, isCancelled: isCancelled)
        let validStatus = (statusRes.status == 0 && !statusRes.timedOut && !statusRes.cancelled && !statusRes.outputIncomplete)
            ? statusRes.stdout
            : nil
        let validDest = (destRes.status == 0 && !destRes.timedOut && !destRes.cancelled && !destRes.outputIncomplete)
            ? destRes.stdout
            : nil
        return parseTimeMachineState(
            statusPlist: validStatus,
            destinationInfoPlist: validDest,
            volumePaths: volumePaths
        )
    }

    private func readProcessInstanceID(pid: pid_t) -> ProcessInstanceID? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &kinfo, &size, nil, 0) == 0, size > 0 else { return nil }
        var pathBuf = [CChar](repeating: 0, count: 4096)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        guard pathLen > 0 else { return nil }
        return ProcessInstanceID(
            pid: pid,
            startTimeSec: Int64(kinfo.kp_proc.p_starttime.tv_sec),
            startTimeUsec: Int32(kinfo.kp_proc.p_starttime.tv_usec),
            executablePath: String(cString: pathBuf)
        )
    }

    private func parentPID(of pid: pid_t) -> pid_t? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, UInt32(mib.count), &kinfo, &size, nil, 0) == 0, size > 0 else { return nil }
        return kinfo.kp_eproc.e_ppid
    }

    private func verifyAppleSigned(pid: pid_t) -> Bool {
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: pid] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess,
              let guestCode = code
        else { return false }

        var req: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, [], &req) == errSecSuccess,
              let requirement = req
        else { return false }

        return SecCodeCheckValidity(guestCode, [], requirement) == errSecSuccess
    }
}

final class LiveProcessController: ProcessControlling {
    private let inspector: ProcessInspecting

    init(inspector: ProcessInspecting) {
        self.inspector = inspector
    }

    func gracefullyTerminateProcess(
        holder: Holder,
        expectedInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        requireAppleSignedAllowlist: Bool,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult {
        if isCancelled() {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedCancelled, detail: nil)
        }

        guard inspector.currentEUID() != 0 else {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedPolicyRejected, detail: "Refused under root")
        }

        // Step 1: Require a non-empty verified volume inventory and a positive live hold BEFORE
        // signaling (never bypass lsof when the drive unmounted between inspection and dispatch!).
        guard !volumePaths.isEmpty else {
            return StopAttemptResult(
                pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                status: .releasedVolume, detail: "Drive has no mounted volumes; skipping signal"
            )
        }
        switch inspector.probeProcessHold(pid: expectedInstance.pid, volumePaths: volumePaths, isCancelled: isCancelled) {
        case .failed(let reason):
            return StopAttemptResult(
                pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                status: .probeFailed, detail: reason
            )
        case .notHolding:
            return StopAttemptResult(
                pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                status: .releasedVolume, detail: "No longer holding files on this drive"
            )
        case .holding(let freshHandles):
            if requireAppleSignedAllowlist {
                let verifiedReadOnly = !freshHandles.isEmpty
                    && freshHandles.allSatisfy(\.isAffirmativelyNonWriting)
                if !verifiedReadOnly {
                    return StopAttemptResult(
                        pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                        status: .skippedPolicyRejected, detail: "Handle changed to write or unknown mode before signal"
                    )
                }
            }
        }

        // Step 1b: Re-verify the target drive attachment & volume inventory AFTER the slow lsof probe!
        guard verifyDriveStillValid() else {
            return StopAttemptResult(
                pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                status: .skippedIdentityChanged, detail: "Target drive attachment or volume inventory changed during hold check"
            )
        }

        if isCancelled() {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedCancelled, detail: nil)
        }

        // Step 2: Arm kqueue EVFILT_PROC watch before final identity verification.
        let kq = kqueue()
        guard kq >= 0 else {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .failedToDeliver, detail: "kqueue failed")
        }
        defer { close(kq) }

        var armEvent = kevent(
            ident: UInt(expectedInstance.pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        if kevent(kq, &armEvent, 1, nil, 0, nil) < 0 {
            if errno == ESRCH {
                return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .alreadyExited, detail: nil)
            }
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .failedToDeliver, detail: "kqueue arm error \(errno)")
        }

        // Step 3: Re-verify exact process instance identity immediately before signaling.
        guard let live = inspector.inspectProcess(pid: expectedInstance.pid, fallbackName: holder.processName) else {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .alreadyExited, detail: nil)
        }
        guard live.uid == inspector.currentUID(),
              live.startTimeSec == expectedInstance.startTimeSec,
              live.startTimeUsec == expectedInstance.startTimeUsec,
              live.executablePath == expectedInstance.executablePath
        else {
            return StopAttemptResult(
                pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                status: .skippedIdentityChanged, detail: "Process identity changed before signal"
            )
        }

        if requireAppleSignedAllowlist {
            guard live.isAppleSigned,
                  let path = live.executablePath,
                  ProcessPolicy.autoStopStatelessPaths.contains(path)
            else {
                return StopAttemptResult(
                    pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
                    status: .skippedPolicyRejected, detail: "Failed Apple-signed allowlist re-verification"
                )
            }
        }

        // Step 4: Non-blocking zero-timeout kevent poll immediately before kill() to catch
        // any exit that happened between arming and identity verification.
        var zeroTS = timespec(tv_sec: 0, tv_nsec: 0)
        var exitCheck = kevent()
        if kevent(kq, nil, 0, &exitCheck, 1, &zeroTS) > 0 {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .alreadyExited, detail: nil)
        }

        if isCancelled() {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedCancelled, detail: nil)
        }

        // Note: macOS exposes no public pidfd_send_signal; POSIX kill(pid) is narrowed to a
        // microsecond window after start-time/path/kqueue verification.
        if kill(expectedInstance.pid, SIGTERM) != 0 {
            if errno == ESRCH {
                return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .alreadyExited, detail: nil)
            }
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .failedToDeliver, detail: "kill failed (errno \(errno))")
        }

        let exited = waitForKqueueExit(kq: kq, timeout: timeout, isCancelled: isCancelled)
        if exited {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .exited, detail: nil)
        }
        if isCancelled() {
            return StopAttemptResult(pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM", status: .skippedCancelled, detail: "Cancelled while waiting for exit")
        }
        return StopAttemptResult(
            pid: expectedInstance.pid, displayName: holder.displayName, method: "SIGTERM",
            status: .stayedOpen, detail: "Did not exit within \(Int(timeout))s; left running"
        )
    }

    func gracefullyQuitGUIApp(
        holder: Holder,
        expectedAppInstance: ProcessInstanceID,
        volumePaths: [String],
        timeout: TimeInterval,
        verifyDriveStillValid: () -> Bool,
        isCancelled: () -> Bool
    ) -> StopAttemptResult {
        let targetPID = expectedAppInstance.pid
        let appName = holder.owningAppName ?? holder.displayName

        if isCancelled() {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedCancelled, detail: nil)
        }

        // Step 1: Require a non-empty verified volume inventory and positive live hold BEFORE Quit!
        guard !volumePaths.isEmpty else {
            return StopAttemptResult(
                pid: targetPID, displayName: appName, method: "Quit",
                status: .releasedVolume, detail: "Drive has no mounted volumes; skipping Quit"
            )
        }
        do {
            let holderIsHelper = (holder.pid != targetPID)
            var confirmedHold = false
            if holderIsHelper {
                if let expectedHelper = holder.instanceID,
                   let liveBefore = inspector.inspectProcess(pid: holder.pid, fallbackName: holder.processName),
                   liveBefore.startTimeSec == expectedHelper.startTimeSec,
                   liveBefore.startTimeUsec == expectedHelper.startTimeUsec,
                   liveBefore.executablePath == expectedHelper.executablePath
                {
                    switch inspector.probeProcessHold(pid: holder.pid, volumePaths: volumePaths, isCancelled: isCancelled) {
                    case .holding:
                        if let liveAfter = inspector.inspectProcess(pid: holder.pid, fallbackName: holder.processName),
                           liveAfter.startTimeSec == expectedHelper.startTimeSec,
                           liveAfter.startTimeUsec == expectedHelper.startTimeUsec,
                           liveAfter.executablePath == expectedHelper.executablePath
                        {
                            confirmedHold = true
                        }
                    case .failed(let reason):
                        return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .probeFailed, detail: reason)
                    case .notHolding:
                        break
                    }
                }
            }
            if !confirmedHold {
                switch inspector.probeProcessHold(pid: targetPID, volumePaths: volumePaths, isCancelled: isCancelled) {
                case .holding:
                    confirmedHold = true
                case .failed(let reason):
                    return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .probeFailed, detail: reason)
                case .notHolding:
                    return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .releasedVolume, detail: "No longer holding files on this drive")
                }
            }
        }

        // Step 1b: Re-verify drive attachment & volume inventory after lsof!
        guard verifyDriveStillValid() else {
            return StopAttemptResult(
                pid: targetPID, displayName: appName, method: "Quit",
                status: .skippedIdentityChanged, detail: "Target drive attachment or volume inventory changed during hold check"
            )
        }

        if isCancelled() {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedCancelled, detail: nil)
        }

        // Step 2: Arm kqueue EVFILT_PROC watch on targetPID before final identity verification.
        let kq = kqueue()
        guard kq >= 0 else {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .failedToDeliver, detail: "kqueue failed")
        }
        defer { close(kq) }

        var armEvent = kevent(
            ident: UInt(targetPID),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE | EV_ONESHOT),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        if kevent(kq, &armEvent, 1, nil, 0, nil) < 0 {
            if errno == ESRCH {
                return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .alreadyExited, detail: nil)
            }
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .failedToDeliver, detail: "kqueue arm error \(errno)")
        }

        // Step 3: Re-verify exact app ProcessInstanceID AND acquire NSRunningApplication immediately before delivery.
        guard let live = inspector.inspectProcess(pid: targetPID, fallbackName: appName) else {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .alreadyExited, detail: nil)
        }
        guard live.uid == inspector.currentUID(),
              live.startTimeSec == expectedAppInstance.startTimeSec,
              live.startTimeUsec == expectedAppInstance.startTimeUsec,
              live.executablePath == expectedAppInstance.executablePath
        else {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedIdentityChanged, detail: "App instance changed before Quit")
        }

        guard let app = NSRunningApplication(processIdentifier: targetPID),
              (app.activationPolicy == .regular || app.activationPolicy == .accessory),
              app.bundleIdentifier != "com.apple.finder",
              app.bundleIdentifier != AppInfo.bundleIdentifier
        else {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedPolicyRejected, detail: "App is not quit-eligible")
        }

        if let expectedBundle = holder.bundleIdentifier, app.bundleIdentifier != expectedBundle {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedIdentityChanged, detail: "Bundle identifier mismatch")
        }
        if let appExec = app.executableURL?.standardizedFileURL.path,
           appExec != URL(fileURLWithPath: expectedAppInstance.executablePath).standardizedFileURL.path
        {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedIdentityChanged, detail: "App executable path mismatch")
        }

        // Step 4: Non-blocking kevent check + final cancellation check immediately before delivery.
        var zeroTS = timespec(tv_sec: 0, tv_nsec: 0)
        var exitCheck = kevent()
        if kevent(kq, nil, 0, &exitCheck, 1, &zeroTS) > 0 {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .alreadyExited, detail: nil)
        }
        if isCancelled() {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedCancelled, detail: nil)
        }

        // Bring regular GUI apps forward so any "Save changes?" sheet is visible to the user.
        if app.activationPolicy == .regular {
            _ = app.activate(options: [])
        }
        if isCancelled() {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedCancelled, detail: nil)
        }
        let delivered = app.terminate()
        if !delivered && !app.isTerminated {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .failedToDeliver, detail: "macOS declined quit request")
        }

        let exited = waitForKqueueExit(kq: kq, timeout: timeout, isCancelled: isCancelled)
        if exited || app.isTerminated {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .exited, detail: nil)
        }
        if isCancelled() {
            return StopAttemptResult(pid: targetPID, displayName: appName, method: "Quit", status: .skippedCancelled, detail: nil)
        }
        return StopAttemptResult(
            pid: targetPID, displayName: appName, method: "Quit",
            status: .stayedOpen, detail: "\(appName) stayed open (it may have unsaved changes)"
        )
    }

    static let finderCloseWindowsScript = """
    on run argv
        set closedCount to 0
        tell application "Finder"
            set winList to every Finder window
            repeat with w in winList
                try
                    set targetPath to POSIX path of (target of w as alias)
                    if targetPath does not end with "/" then
                        set targetPath to targetPath & "/"
                    end if
                    repeat with volPath in argv
                        if targetPath starts with (volPath as text) then
                            close w
                            set closedCount to closedCount + 1
                            exit repeat
                        end if
                    end repeat
                end try
            end repeat
        end tell
        return closedCount as text
    end run
    """

    func closeFinderWindows(onVolumePaths paths: [String], isCancelled: () -> Bool) -> (closed: Bool, error: String?) {
        if isCancelled() { return (false, "Cancelled") }
        guard !paths.isEmpty else { return (false, nil) }

        let normalized = paths.map { normalizeDirectoryPrefix($0) }
        let res = runSubprocess("/usr/bin/osascript", ["-e", Self.finderCloseWindowsScript, "--"] + normalized, timeout: 10.0, isCancelled: isCancelled)
        if res.cancelled { return (false, "Cancelled") }
        if res.timedOut { return (false, "Timed out asking Finder to close windows") }
        if res.status != 0 {
            let err = res.stderrString.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, err.isEmpty ? "Finder denied Automation permission or failed to close windows" : err)
        }
        let count = Int(res.stdoutString.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        return (count > 0, nil)
    }

    func stopTimeMachineBackup(timeout: TimeInterval, isCancelled: () -> Bool) -> (stopped: Bool, error: String?) {
        if isCancelled() { return (false, "Cancelled") }
        let res = runSubprocess("/usr/bin/tmutil", ["stopbackup"], timeout: 10.0, isCancelled: isCancelled)
        if res.cancelled { return (false, "Cancelled") }
        if res.timedOut { return (false, "tmutil stopbackup timed out") }
        if res.status != 0 {
            let err = res.combinedOutput
            return (false, err.isEmpty ? "tmutil stopbackup failed (exit \(res.status))" : err)
        }

        // Wait cleanly for backupd to confirm `.idle` (NEVER treat `.unknown` probe failure as stopped!).
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline && !isCancelled() {
            let state = inspector.queryTimeMachineState(volumePaths: [], isCancelled: isCancelled)
            if state.status == .idle {
                return (true, nil)
            }
            usleep(500_000)
        }
        if isCancelled() { return (false, "Cancelled while waiting for Time Machine to stop") }
        return (false, "Could not confirm Time Machine finished stopping within \(Int(timeout))s")
    }

    private func waitForKqueueExit(kq: Int32, timeout: TimeInterval, isCancelled: () -> Bool) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var outEvent = kevent()
        while ProcessInfo.processInfo.systemUptime < deadline && !isCancelled() {
            let remaining = max(0.0, deadline - ProcessInfo.processInfo.systemUptime)
            let slice = min(0.1, remaining)
            var ts = timespec(tv_sec: Int(slice), tv_nsec: Int((slice - floor(slice)) * 1_000_000_000))
            let n = kevent(kq, nil, 0, &outEvent, 1, &ts)
            if n > 0 {
                return true
            }
            if n < 0 && errno != EINTR {
                return false
            }
        }
        return false
    }
}
