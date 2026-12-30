import Foundation

// MARK: - Injectable Monotonic Clock

protocol MonotonicClock {
    func now() -> TimeInterval
    func sleep(seconds: TimeInterval, isCancelled: () -> Bool)
}

struct SystemMonotonicClock: MonotonicClock {
    func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    func sleep(seconds: TimeInterval, isCancelled: () -> Bool) {
        let deadline = now() + seconds
        while now() < deadline && !isCancelled() {
            let remaining = deadline - now()
            let step = min(0.1, max(0.0, remaining))
            if step > 0 {
                usleep(useconds_t(step * 1_000_000))
            }
        }
    }
}

// MARK: - Target Resolution

enum TargetResolution: Equatable {
    case matched(Drive)
    case notFound
    case ambiguous([Drive])
}

func resolveTarget(_ query: String, in drives: [Drive]) -> TargetResolution {
    let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let bsdQuery = trimmed.replacingOccurrences(of: "/dev/", with: "")
    let normalizedPath = URL(fileURLWithPath: trimmed).standardizedFileURL.path

    // 1. Exact BSD disk ID (always unique)
    if let byBSD = drives.first(where: { $0.id == bsdQuery }) {
        return .matched(byBSD)
    }

    // 2. Exact mount path (always unique)
    if trimmed.hasPrefix("/") {
        let byPath = drives.filter { drive in
            drive.volumes.contains { URL(fileURLWithPath: $0.path).standardizedFileURL.path == normalizedPath }
        }
        if byPath.count == 1 { return .matched(byPath[0]) }
        if byPath.count > 1 { return .ambiguous(byPath) }
    }

    // 3. Exact volume name or joined drive name (must be unambiguous)
    let byName = drives.filter { drive in
        drive.name == trimmed || drive.volumes.contains { $0.name == trimmed }
    }
    if byName.count == 1 { return .matched(byName[0]) }
    if byName.count > 1 { return .ambiguous(byName) }

    return .notFound
}

// MARK: - Eject Engine

final class EjectEngine {
    let disk: DiskBackend
    let inspector: ProcessInspecting
    let controller: ProcessControlling
    let clock: MonotonicClock

    init(
        disk: DiskBackend = LiveDiskBackend(),
        inspector: ProcessInspecting? = nil,
        controller: ProcessControlling? = nil,
        clock: MonotonicClock = SystemMonotonicClock()
    ) {
        self.disk = disk
        let resolvedInspector = inspector ?? LiveProcessInspector(identityResolver: { [disk] bsd in
            disk.resolveIdentity(forBSDName: bsd)
        })
        self.inspector = resolvedInspector
        self.controller = controller ?? LiveProcessController(inspector: resolvedInspector)
        self.clock = clock
    }

    // MARK: - Read-only Inspection

    func inspect(
        _ drive: Drive,
        dissenter: DissenterHint? = nil,
        isCancelled: () -> Bool = { false }
    ) -> DriveInspection {
        let volumePaths = drive.volumes.map(\.path)
        let lsof = inspector.scanOpenFiles(onVolumePaths: volumePaths, isCancelled: isCancelled)
        let nestedScan = inspector.findNestedDiskImages(volumes: drive.volumes, isCancelled: isCancelled)
        let tmState = inspector.queryTimeMachineState(volumePaths: volumePaths, isCancelled: isCancelled)

        var byPID: [pid_t: (raw: RawLsofProcess?, source: EvidenceSource, fallbackName: String)] = [:]
        for proc in lsof.processes {
            byPID[proc.pid] = (proc, .lsof, proc.command)
        }

        if let hint = dissenter {
            if let existing = byPID[hint.pid] {
                byPID[hint.pid] = (existing.raw, .both, existing.fallbackName)
            } else {
                let fallback = hint.nameOrPath.isEmpty
                    ? "PID \(hint.pid)"
                    : URL(fileURLWithPath: hint.nameOrPath).lastPathComponent
                byPID[hint.pid] = (nil, .dissenter, fallback)
            }
        }

        let currentUID = inspector.currentUID()
        var holders: [Holder] = []

        for (pid, entry) in byPID {
            let live = inspector.inspectProcess(pid: pid, fallbackName: entry.fallbackName)
            let handles = entry.raw?.handles ?? []
            let holder = classifyHolder(
                pid: pid,
                info: live,
                fallbackName: entry.fallbackName,
                fallbackUID: entry.raw?.uid,
                handles: handles,
                source: entry.source,
                currentUID: currentUID
            )
            holders.append(holder)
        }

        holders.sort { lhs, rhs in
            if lhs.category.rawValue != rhs.category.rawValue {
                return lhs.category.rawValue < rhs.category.rawValue
            }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            return lhs.pid < rhs.pid
        }

        var diagnostics = lsof.diagnostics
        var completeness = lsof.completeness
        if !nestedScan.complete {
            if let d = nestedScan.diagnostic { diagnostics.append(d) }
            if completeness == .completeForCurrentUser {
                completeness = .partial
            }
        }

        return DriveInspection(
            drive: drive,
            holders: holders,
            nestedDiskImages: nestedScan.images,
            timeMachine: tmState,
            scanCompleteness: completeness,
            scanDiagnostics: diagnostics,
            dissenter: dissenter
        )
    }

    func buildRemediation(from inspection: DriveInspection, isBusyResult: Bool = false) -> AvailableRemediation {
        var seenApps = Set<pid_t>()
        var autoStopIndexers: [Holder] = []
        var guiApps: [Holder] = []
        var closeFinder = false
        var hasFinderCopy = false
        var analysis: [Holder] = []
        var cli: [Holder] = []
        var openSpotlight = false
        var shellInstructions: [String] = []
        var protectedReasons: [String] = []

        for h in inspection.holders {
            switch h.category {
            case .appleStatelessIndexer:
                autoStopIndexers.append(h)
            case .guiApp:
                let key = h.owningAppPID ?? h.pid
                if seenApps.insert(key).inserted {
                    guiApps.append(h)
                }
            case .finder:
                closeFinder = true
            case .finderCopy:
                hasFinderCopy = true
                protectedReasons.append(h.guidance)
            case .appleAnalysisService:
                analysis.append(h)
            case .cliProcess:
                cli.append(h)
            case .spotlightDaemon:
                openSpotlight = true
                protectedReasons.append(h.guidance)
            case .shell:
                shellInstructions.append(h.guidance)
            case .timeMachine:
                protectedReasons.append(h.guidance)
            case .protectedDaemon:
                protectedReasons.append(h.guidance)
            }
        }

        if hasFinderCopy {
            closeFinder = false
        }

        let canStopTM = inspection.timeMachine.canSafelyOfferStop
        if inspection.timeMachine.status == .runningOtherOrUnconfirmedTarget
            && inspection.holders.contains(where: { $0.category == .timeMachine })
        {
            protectedReasons.append("Time Machine is active, but Cast Off could not confirm this drive is the active backup target. Stop the backup in Time Machine settings if needed.")
        }

        // Only offer nested disk images that have a verified strong attachment identity.
        let verifiedNestedImages = inspection.nestedDiskImages.filter { $0.attachedIdentity?.hasStrongIdentity == true }
        let unverifiedNestedImages = inspection.nestedDiskImages.filter { $0.attachedIdentity?.hasStrongIdentity != true }
        for unv in unverifiedNestedImages {
            protectedReasons.append("Nested disk image \(URL(fileURLWithPath: unv.imagePath).lastPathComponent) is mounted on this drive, but its attachment could not be verified automatically.")
        }

        // Only offer Spotlight Privacy Settings for zero-visible-holder results when macOS
        // actually reported the drive as busy (not on an idle read-only Inspect!).
        if isBusyResult && inspection.holders.isEmpty && inspection.nestedDiskImages.isEmpty && !canStopTM
            && inspection.scanCompleteness == .completeForCurrentUser
        {
            openSpotlight = true
        }

        // Order Apple background services consumer-first so XPC clients exit before
        // `cloudphotod` and `photolibraryd` (preventing launchd respawn before unmount).
        analysis.sort { lhs, rhs in
            let pL = ProcessPolicy.appleServiceStopPriority(executablePath: lhs.executablePath, processName: lhs.processName)
            let pR = ProcessPolicy.appleServiceStopPriority(executablePath: rhs.executablePath, processName: rhs.processName)
            if pL != pR { return pL < pR }
            if lhs.displayName != rhs.displayName {
                return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
            }
            return lhs.pid < rhs.pid
        }

        return AvailableRemediation(
            autoStopIndexers: autoStopIndexers,
            quitApps: guiApps,
            closeFinderWindows: closeFinder,
            nestedDiskImages: verifiedNestedImages,
            stopTimeMachineBackup: canStopTM,
            stopAnalysisServices: analysis,
            stopCLIProcesses: cli,
            openSpotlightSettings: openSpotlight,
            shellInstructions: shellInstructions,
            protectedReasons: Array(NSOrderedSet(array: protectedReasons)) as? [String] ?? protectedReasons
        )
    }

    // MARK: - Primary Eject Flow

    func performEject(
        _ originalDrive: Drive,
        options: EjectOptions = EjectOptions(),
        isCancelled: () -> Bool = { false },
        onProgress: (EjectProgress) -> Void = { _ in }
    ) -> EjectOutcome {
        if inspector.currentEUID() == 0 {
            return .failed(
                .permissionDenied,
                "Cast Off refuses to run as root to protect system daemons.",
                emptyReport(for: originalDrive)
            )
        }

        if isCancelled() {
            return .cancelled(emptyReport(for: originalDrive))
        }

        onProgress(.checkingDrive)

        let verifiedDrive: Drive
        switch disk.verifyAttachment(for: originalDrive) {
        case .disconnected:
            return .disconnected(emptyReport(for: originalDrive))
        case .replaced:
            return .replaced(emptyReport(for: originalDrive, notes: ["Original drive was replaced by another medium at \(originalDrive.id)."]))
        case .present(let refreshed):
            verifiedDrive = refreshed
        }

        guard verifiedDrive.identity.hasStrongIdentity else {
            return .failed(
                .unsupportedTopology,
                "Could not verify a strong hardware/session identity for \(verifiedDrive.name); refusing to mutate disk.",
                emptyReport(for: verifiedDrive)
            )
        }

        if verifiedDrive.isMultiStore {
            return .failed(
                .unsupportedTopology,
                "\(verifiedDrive.name) belongs to a multi-disk APFS/RAID container, which Cast Off does not eject automatically.",
                emptyReport(for: verifiedDrive)
            )
        }

        // Dry run inspects without locking or mutating anything and NEVER returns `.ejected`.
        if options.dryRun {
            onProgress(.scanningHolders)
            let inspection = inspect(verifiedDrive, isCancelled: isCancelled)
            let remediation = buildRemediation(from: inspection)
            var notes = ["Dry run only — drive is still mounted. Do not unplug."]
            let autoTargets = inspection.holders.filter(\.isAutoStoppable)
            if !autoTargets.isEmpty && options.autoStopSafeIndexers {
                notes.append("Would gracefully stop verified read-only Apple indexers: \(autoTargets.map(\.displayName).joined(separator: ", "))")
            }
            let report = makeReport(verifiedDrive, [], [], false, false, inspection, remediation, notes)
            if inspection.scanCompleteness != .completeForCurrentUser {
                return .dryRunUncertain(report)
            }
            if inspection.holders.isEmpty && inspection.nestedDiskImages.isEmpty && !inspection.timeMachine.canSafelyOfferStop {
                return .dryRunClear(report)
            }
            return .blocked(.busy, "Dry run detected active holders on \(verifiedDrive.name).", report)
        }

        guard let lock = disk.acquireLock(for: verifiedDrive) else {
            return .failed(
                .alreadyInProgress,
                "Another Cast Off operation is already working on \(verifiedDrive.name).",
                emptyReport(for: verifiedDrive)
            )
        }
        defer { lock.release() }

        var stopAttempts: [StopAttemptResult] = []
        var nestedEjected: [String] = []
        var tmStopped = false
        var finderClosed = false
        var notes: [String] = []
        var signaledInstances = Set<ProcessInstanceID>()

        // Attempt 1: Normal two-phase whole-disk unmount -> eject.
        onProgress(.ejecting)
        switch attemptTwoPhaseEject(verifiedDrive, lock: lock, isCancelled: isCancelled, onProgress: onProgress) {
        case .ejected:
            return .ejected(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes))
        case .disconnected:
            return .disconnected(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes))
        case .replaced:
            return .replaced(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes))
        case .cancelled:
            return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes))
        case .unmountedButEjectFailed(let fc, let msg):
            return .unmountedButEjectFailed(fc, msg, makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes))
        case .failed(let fc, let msg, let initialDissenter, let osReportedBusy, let callbackPending):
            if !fc.isRemediationEligible {
                return .failed(fc, msg, makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, nil, nil, notes, osReportedBusy: false, hadPendingTimeout: callbackPending))
            }

            // If macOS did NOT report busy/vetoed (e.g. a volume remounted locally after unmount
            // succeeded), do NOT auto-stop indexers, do NOT run active remediation, and do NOT
            // attach actionable remediation or Spotlight hints; let the user retry or wait passively.
            if !osReportedBusy {
                onProgress(.scanningHolders)
                let inspection = inspect(verifiedDrive, dissenter: initialDissenter, isCancelled: isCancelled)
                if isCancelled() {
                    return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, nil, notes, osReportedBusy: false))
                }
                return .blocked(fc, msg, makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, nil, notes, osReportedBusy: false))
            }

            onProgress(.scanningHolders)
            var inspection = inspect(verifiedDrive, dissenter: initialDissenter, isCancelled: isCancelled)
            if isCancelled() {
                return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, nil, notes))
            }

            let remediation = buildRemediation(from: inspection, isBusyResult: true)
            var didAnyCooperativeWork = false

            // A. Nested disk images (attachment-verified!)
            if options.ejectNestedImages && !remediation.nestedDiskImages.isEmpty {
                for img in remediation.nestedDiskImages {
                    if isCancelled() {
                        return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, remediation, notes))
                    }
                    switch ejectNestedImage(img, parentDriveName: verifiedDrive.name, isCancelled: isCancelled, onProgress: onProgress, notes: &notes) {
                    case .ejected:
                        nestedEjected.append(img.imagePath)
                        didAnyCooperativeWork = true
                    case .pendingTimeout(let innerDrive, let msg):
                        return .failed(
                            .timedOut,
                            msg,
                            makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, nil, notes, osReportedBusy: false, hadPendingTimeout: true, pendingRecoveryDrive: innerDrive)
                        )
                    case .unmountedNeedsEject(let innerDrive, let msg):
                        return .unmountedButEjectFailed(
                            .busy,
                            msg,
                            makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, nil, notes, osReportedBusy: false, pendingRecoveryDrive: innerDrive)
                        )
                    case .failedOrSkipped:
                        break
                    }
                }
            }

            // B. Confirmed active Time Machine backup targeting this drive (shared fail-closed dispatch guard)
            if options.stopTimeMachineBackup && inspection.timeMachine.canSafelyOfferStop {
                if executeStopTimeMachineBackup(
                    for: verifiedDrive, timeout: options.backupStopTimeout,
                    isCancelled: isCancelled, onProgress: onProgress, notes: &notes
                ) {
                    tmStopped = true
                    didAnyCooperativeWork = true
                }
            }

            // C. Close Finder windows pointing to this drive (shared fail-closed dispatch guard)
            if options.closeFinderWindows && remediation.closeFinderWindows {
                if executeCloseFinderWindows(
                    for: verifiedDrive, isCancelled: isCancelled, onProgress: onProgress, notes: &notes
                ) {
                    finderClosed = true
                    didAnyCooperativeWork = true
                }
            }

            // D. Quit approved GUI apps via NSRunningApplication.terminate()
            if options.quitApps && !remediation.quitApps.isEmpty {
                for appHolder in remediation.quitApps {
                    if isCancelled() {
                        return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, remediation, notes))
                    }
                    guard let expectedAppInstance = appHolder.owningAppInstanceID ?? appHolder.instanceID,
                          case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else { continue }
                    let expectedVols = liveDrive.volumes
                    onProgress(.stopping(appHolder.owningAppName ?? appHolder.displayName))
                    let attempt = controller.gracefullyQuitGUIApp(
                        holder: appHolder,
                        expectedAppInstance: expectedAppInstance,
                        volumePaths: expectedVols.map(\.path),
                        timeout: options.appQuitTimeout,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                    if isCooperativeProgress(attempt.status) {
                        didAnyCooperativeWork = true
                    }
                }
            }

            // D2. Stop verified read-only Apple stateless indexers/readers BEFORE stopping Apple
            // background/Photos daemons so readers (e.g. WallpaperImageExtension, searchtoold)
            // cannot wake `photolibraryd` back up over XPC while it shuts down.
            if options.autoStopSafeIndexers && options.stopAnalysisServices && !remediation.stopAnalysisServices.isEmpty {
                let approvedIDs = Set(remediation.stopAnalysisServices.compactMap(\.instanceID))
                let preAutoProgress = runSingleAutoStopPass(
                    drive: verifiedDrive,
                    inspection: inspection,
                    timeout: options.serviceStopTimeout,
                    excludingApprovedInstanceIDs: approvedIDs,
                    signaledInstances: &signaledInstances,
                    stopAttempts: &stopAttempts,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
                if preAutoProgress { didAnyCooperativeWork = true }
            }

            // E. Stop approved Apple background/analysis services (consumer-first order)
            if options.stopAnalysisServices && !remediation.stopAnalysisServices.isEmpty {
                for h in remediation.stopAnalysisServices {
                    if isCancelled() { break }
                    guard let inst = h.instanceID,
                          case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else { continue }
                    let expectedVols = liveDrive.volumes
                    onProgress(.stopping(h.displayName))
                    let attempt = controller.gracefullyTerminateProcess(
                        holder: h, expectedInstance: inst, volumePaths: expectedVols.map(\.path), timeout: options.serviceStopTimeout,
                        requireAppleSignedAllowlist: false,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                    if isCooperativeProgress(attempt.status) { didAnyCooperativeWork = true }
                }
            }

            // F. Stop approved user CLI processes (never shells!)
            if options.stopCLIProcesses && !remediation.stopCLIProcesses.isEmpty {
                for h in remediation.stopCLIProcesses {
                    if isCancelled() { break }
                    guard let inst = h.instanceID,
                          case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else { continue }
                    let expectedVols = liveDrive.volumes
                    onProgress(.stopping(h.displayName))
                    let attempt = controller.gracefullyTerminateProcess(
                        holder: h, expectedInstance: inst, volumePaths: expectedVols.map(\.path), timeout: options.serviceStopTimeout,
                        requireAppleSignedAllowlist: false,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                    if isCooperativeProgress(attempt.status) { didAnyCooperativeWork = true }
                }
            }

            // G. Freshly re-inspect if cooperative actions ran (catches newly spawned blockers
            // or read->write transitions before deciding whether auto-stop is safe!).
            if didAnyCooperativeWork && !isCancelled() {
                inspection = inspect(verifiedDrive, isCancelled: isCancelled)
            }

            // H. Single-pass auto-stop for strictly verified read-only Apple stateless indexers.
            if options.autoStopSafeIndexers {
                let autoProgress = runSingleAutoStopPass(
                    drive: verifiedDrive,
                    inspection: inspection,
                    timeout: options.serviceStopTimeout,
                    signaledInstances: &signaledInstances,
                    stopAttempts: &stopAttempts,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
                if autoProgress { didAnyCooperativeWork = true }
            }

            if isCancelled() {
                return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, remediation, notes))
            }

            // If we performed cooperative cleanup, run a bounded settle retry (up to 3 attempts,
            // zero re-signaling) so newly exited processes finish releasing kernel vnodes.
            if didAnyCooperativeWork {
                return finishWithBoundedEjectRetry(
                    drive: verifiedDrive,
                    lock: lock,
                    stopAttempts: stopAttempts,
                    nestedEjected: nestedEjected,
                    tmStopped: tmStopped,
                    finderClosed: finderClosed,
                    initialInspection: inspection,
                    notes: notes,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
            }

            return .blocked(fc, msg, makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, inspection, remediation, notes, osReportedBusy: true))
        }
    }

    // MARK: - Eject-Only Recovery (for "Retry Physical Eject")

    /// Retries physical eject ONLY for an already-unmounted, attachment-verified, single-store disk.
    /// NEVER calls `unmountWholeDisk` and NEVER stops any process: if any volume has remounted,
    /// refuses immediately so the user's approval cannot silently change into an unmount.
    func performPhysicalEjectOnly(
        _ originalDrive: Drive,
        isCancelled: () -> Bool = { false },
        onProgress: (EjectProgress) -> Void = { _ in }
    ) -> EjectOutcome {
        if inspector.currentEUID() == 0 {
            return .failed(.permissionDenied, "Cast Off refuses to run as root.", emptyReport(for: originalDrive))
        }
        if isCancelled() {
            return .cancelled(emptyReport(for: originalDrive))
        }

        onProgress(.checkingDrive)
        // Enforce strict per-attachment matching (exact appearanceTime bit-match, never falling
        // back to mediaUUID alone) for EVERY physical-eject-only recovery attempt (both GUI & CLI),
        // while preserving `mediaKind` and `nestedParentDriveName`!
        let strictOriginal = originalDrive.with(identity: originalDrive.identity.requiringExactAttachment())
        guard strictOriginal.identity.hasStrongIdentity else {
            return .failed(.unsupportedTopology, "Missing per-attachment timestamp for safe physical-eject-only recovery.", emptyReport(for: originalDrive))
        }

        let verifiedDrive: Drive
        switch disk.verifyAttachment(for: strictOriginal) {
        case .disconnected:
            return .disconnected(emptyReport(for: originalDrive))
        case .replaced:
            return .replaced(emptyReport(for: originalDrive, notes: ["Original drive was replaced by another medium at \(originalDrive.id)."]))
        case .present(let refreshed):
            verifiedDrive = refreshed
        }

        guard verifiedDrive.identity.hasStrongIdentity, verifiedDrive.topology == .singleStore else {
            return .failed(.unsupportedTopology, "Drive topology or identity could not be verified for physical eject.", emptyReport(for: verifiedDrive))
        }

        guard verifiedDrive.volumes.isEmpty else {
            return .failed(
                .busy,
                "Volumes on \(verifiedDrive.name) have remounted since the earlier unmount. Use normal Eject instead.",
                emptyReport(for: verifiedDrive)
            )
        }

        guard let lock = disk.acquireLock(for: verifiedDrive) else {
            return .failed(.alreadyInProgress, "Another Cast Off operation is already working on \(verifiedDrive.name).", emptyReport(for: verifiedDrive))
        }
        defer { lock.release() }

        // Re-verify exact attachment, single-store topology, and empty volume inventory after taking the lock.
        let lockedDrive: Drive
        switch disk.verifyAttachment(for: strictOriginal) {
        case .disconnected:
            return .disconnected(emptyReport(for: originalDrive))
        case .replaced:
            return .replaced(emptyReport(for: originalDrive))
        case .present(let d):
            lockedDrive = d
        }
        guard lockedDrive.identity.hasStrongIdentity, lockedDrive.topology == .singleStore else {
            return .failed(.unsupportedTopology, "Drive topology changed before physical eject.", emptyReport(for: lockedDrive))
        }
        guard lockedDrive.volumes.isEmpty else {
            return .failed(
                .busy,
                "Volumes on \(lockedDrive.name) have remounted. Use normal Eject instead.",
                emptyReport(for: lockedDrive)
            )
        }

        if isCancelled() {
            return .cancelled(emptyReport(for: lockedDrive))
        }

        onProgress(.inFlightEject)
        let ejectResult = disk.ejectWholeDisk(for: lockedDrive, lock: lock)
        if ejectResult.succeeded {
            return .ejected(emptyReport(for: lockedDrive))
        }
        if ejectResult.callbackPending {
            return .failed(
                ejectResult.failureClass ?? .timedOut,
                ejectResult.details,
                makeReport(lockedDrive, [], [], false, false, nil, nil, [], osReportedBusy: false, hadPendingTimeout: true)
            )
        }

        switch disk.verifyAttachment(for: strictOriginal) {
        case .disconnected:
            return .disconnected(emptyReport(for: lockedDrive))
        case .replaced:
            return .replaced(emptyReport(for: lockedDrive))
        case .present(let after):
            if after.volumes.isEmpty && after.topology == .singleStore {
                return .unmountedButEjectFailed(ejectResult.failureClass ?? .unknown, ejectResult.details, emptyReport(for: after))
            }
            return .failed(ejectResult.failureClass ?? .unknown, ejectResult.details, emptyReport(for: after))
        }
    }

    // MARK: - User-Approved Cooperative Remediation (GUI & interactive flow)

    func remediateAndEject(
        _ originalDrive: Drive,
        actions: [ApprovedAction],
        autoStopSafeIndexers: Bool = true,
        isCancelled: () -> Bool = { false },
        onProgress: (EjectProgress) -> Void = { _ in }
    ) -> EjectOutcome {
        if inspector.currentEUID() == 0 {
            return .failed(.permissionDenied, "Cast Off refuses to run as root.", emptyReport(for: originalDrive))
        }
        if isCancelled() {
            return .cancelled(emptyReport(for: originalDrive))
        }

        let verifiedDrive: Drive
        switch disk.verifyAttachment(for: originalDrive) {
        case .disconnected:
            return .disconnected(emptyReport(for: originalDrive))
        case .replaced:
            return .replaced(emptyReport(for: originalDrive))
        case .present(let refreshed):
            verifiedDrive = refreshed
        }

        guard verifiedDrive.identity.hasStrongIdentity else {
            return .failed(.unsupportedTopology, "Missing verified hardware identity for \(verifiedDrive.name).", emptyReport(for: verifiedDrive))
        }
        if verifiedDrive.isMultiStore {
            return .failed(.unsupportedTopology, "\(verifiedDrive.name) belongs to a multi-disk APFS/RAID container, which Cast Off does not eject automatically.", emptyReport(for: verifiedDrive))
        }

        guard let lock = disk.acquireLock(for: verifiedDrive) else {
            return .failed(.alreadyInProgress, "Another Cast Off operation is already working on \(verifiedDrive.name).", emptyReport(for: verifiedDrive))
        }
        defer { lock.release() }

        // Always retry a normal non-force two-phase eject FIRST — even when `actions` is empty
        // (e.g. user unchecked all boxes and clicked Apply)! If the drive is free, it ejects
        // immediately with ZERO process stops (including zero indexer SIGTERM); and if macOS does
        // NOT report busy, refuse active stops and auto-stop!
        onProgress(.ejecting)
        switch attemptTwoPhaseEject(verifiedDrive, lock: lock, isCancelled: isCancelled, onProgress: onProgress) {
        case .ejected:
            return .ejected(emptyReport(for: verifiedDrive))
        case .disconnected:
            return .disconnected(emptyReport(for: verifiedDrive))
        case .replaced:
            return .replaced(emptyReport(for: verifiedDrive))
        case .cancelled:
            return .cancelled(emptyReport(for: verifiedDrive))
        case .unmountedButEjectFailed(let fc, let msg):
            return .unmountedButEjectFailed(fc, msg, emptyReport(for: verifiedDrive))
        case .failed(let fc, let msg, _, let osReportedBusy, let callbackPending):
            if !fc.isRemediationEligible {
                return .failed(fc, msg, makeReport(verifiedDrive, [], [], false, false, nil, nil, [], osReportedBusy: false, hadPendingTimeout: callbackPending))
            }
            if !osReportedBusy {
                let insp = inspect(verifiedDrive, isCancelled: isCancelled)
                return .blocked(fc, msg, makeReport(verifiedDrive, [], [], false, false, insp, nil, [], osReportedBusy: false))
            }
        }

        let freshInspection = inspect(verifiedDrive, isCancelled: isCancelled)
        if isCancelled() {
            return .cancelled(makeReport(verifiedDrive, [], [], false, false, freshInspection, nil, []))
        }

        var stopAttempts: [StopAttemptResult] = []
        var nestedEjected: [String] = []
        var tmStopped = false
        var finderClosed = false
        var notes: [String] = []
        var signaledInstances = Set<ProcessInstanceID>()

        // Reorder approved actions so GUI apps & Finder run before Apple background services,
        // and Apple background services are consolidated and ordered consumer-first
        // (extensions/analysis -> cloudphotod -> photolibraryd) to prevent launchd XPC respawn.
        var nonAnalysisActions: [ApprovedAction] = []
        var analysisTargets: [ApprovedProcessTarget] = []
        for action in actions {
            if case .stopAnalysisServices(let targets) = action {
                analysisTargets.append(contentsOf: targets)
            } else {
                nonAnalysisActions.append(action)
            }
        }
        if !analysisTargets.isEmpty {
            analysisTargets.sort { lhs, rhs in
                let pL = ProcessPolicy.appleServiceStopPriority(
                    executablePath: lhs.instanceID.executablePath,
                    processName: URL(fileURLWithPath: lhs.instanceID.executablePath).lastPathComponent
                )
                let pR = ProcessPolicy.appleServiceStopPriority(
                    executablePath: rhs.instanceID.executablePath,
                    processName: URL(fileURLWithPath: rhs.instanceID.executablePath).lastPathComponent
                )
                if pL != pR { return pL < pR }
                if lhs.displayName != rhs.displayName {
                    return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
                }
                return lhs.instanceID.pid < rhs.instanceID.pid
            }
        }
        let orderedActions = nonAnalysisActions + (analysisTargets.isEmpty ? [] : [.stopAnalysisServices(targets: analysisTargets)])

        for action in orderedActions {
            if isCancelled() {
                return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, freshInspection, nil, notes))
            }

            // Before stopping Apple background/Photos daemons, gracefully stop verified read-only
            // stateless readers so they cannot wake photolibraryd over XPC during shutdown.
            if case .stopAnalysisServices(let targets) = action, autoStopSafeIndexers {
                let approvedIDs = Set(targets.map(\.instanceID))
                _ = runSingleAutoStopPass(
                    drive: verifiedDrive,
                    inspection: freshInspection,
                    timeout: 5.0,
                    excludingApprovedInstanceIDs: approvedIDs,
                    signaledInstances: &signaledInstances,
                    stopAttempts: &stopAttempts,
                    isCancelled: isCancelled,
                    onProgress: onProgress
                )
                if isCancelled() {
                    return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, freshInspection, nil, notes))
                }
            }

            switch action {
            case .ejectNestedImages(let approvedImages):
                for approved in approvedImages {
                    if isCancelled() { break }
                    guard let expectedID = approved.attachedIdentity, expectedID.hasStrongIdentity else {
                        notes.append("Skipped nested image \(URL(fileURLWithPath: approved.imagePath).lastPathComponent): missing verified attachment identity.")
                        continue
                    }
                    guard let liveImg = freshInspection.nestedDiskImages.first(where: { $0.imagePath == approved.imagePath }) else {
                        notes.append("Nested image \(URL(fileURLWithPath: approved.imagePath).lastPathComponent) is no longer mounted.")
                        continue
                    }
                    guard let liveID = liveImg.attachedIdentity, liveID.matches(expectedID) else {
                        notes.append("Skipped nested image \(URL(fileURLWithPath: approved.imagePath).lastPathComponent): attached disk identity changed.")
                        continue
                    }
                    switch ejectNestedImage(liveImg, parentDriveName: verifiedDrive.name, isCancelled: isCancelled, onProgress: onProgress, notes: &notes) {
                    case .ejected:
                        nestedEjected.append(liveImg.imagePath)
                    case .pendingTimeout(let innerDrive, let msg):
                        return .failed(
                            .timedOut,
                            msg,
                            makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, freshInspection, nil, notes, osReportedBusy: false, hadPendingTimeout: true, pendingRecoveryDrive: innerDrive)
                        )
                    case .unmountedNeedsEject(let innerDrive, let msg):
                        return .unmountedButEjectFailed(
                            .busy,
                            msg,
                            makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, freshInspection, nil, notes, osReportedBusy: false, pendingRecoveryDrive: innerDrive)
                        )
                    case .failedOrSkipped:
                        break
                    }
                }

            case .stopTimeMachineBackup:
                if executeStopTimeMachineBackup(
                    for: verifiedDrive, timeout: 30.0,
                    isCancelled: isCancelled, onProgress: onProgress, notes: &notes
                ) {
                    tmStopped = true
                }

            case .closeFinderWindows:
                if executeCloseFinderWindows(
                    for: verifiedDrive, isCancelled: isCancelled, onProgress: onProgress, notes: &notes
                ) {
                    finderClosed = true
                }

            case .quitApps(let targets):
                var seenInstances = Set<ProcessInstanceID>()
                for target in targets {
                    if isCancelled() { break }
                    guard seenInstances.insert(target.instanceID).inserted else { continue }
                    guard case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "Quit",
                            status: .skippedIdentityChanged, detail: "Target drive attachment changed before Quit"
                        ))
                        continue
                    }
                    let expectedVols = liveDrive.volumes
                    guard let holder = freshInspection.holders.first(where: {
                        $0.category == .guiApp
                            && ($0.owningAppInstanceID == target.instanceID || $0.instanceID == target.instanceID)
                            && (target.bundleIdentifier == nil || $0.bundleIdentifier == target.bundleIdentifier)
                    }) else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "Quit",
                            status: .skippedIdentityChanged, detail: "App exited, changed, or released drive before Quit"
                        ))
                        continue
                    }
                    onProgress(.stopping(target.displayName))
                    let attempt = controller.gracefullyQuitGUIApp(
                        holder: holder,
                        expectedAppInstance: target.instanceID,
                        volumePaths: expectedVols.map(\.path),
                        timeout: 20.0,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                }

            case .stopAnalysisServices(let targets):
                for target in targets {
                    if isCancelled() { break }
                    guard case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "SIGTERM",
                            status: .skippedIdentityChanged, detail: "Target drive attachment changed before signal"
                        ))
                        continue
                    }
                    let expectedVols = liveDrive.volumes
                    guard let holder = freshInspection.holders.first(where: {
                        $0.category == .appleAnalysisService && $0.instanceID == target.instanceID
                    }) else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "SIGTERM",
                            status: .skippedIdentityChanged, detail: "Service exited, changed, or changed category before signal"
                        ))
                        continue
                    }
                    onProgress(.stopping(holder.displayName))
                    let attempt = controller.gracefullyTerminateProcess(
                        holder: holder, expectedInstance: target.instanceID, volumePaths: expectedVols.map(\.path), timeout: 5.0,
                        requireAppleSignedAllowlist: false,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                }

            case .stopCLIProcesses(let targets):
                for target in targets {
                    if isCancelled() { break }
                    guard case .present(let liveDrive) = disk.verifyAttachment(for: verifiedDrive),
                          liveDrive.topology == .singleStore
                    else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "SIGTERM",
                            status: .skippedIdentityChanged, detail: "Target drive attachment changed before signal"
                        ))
                        continue
                    }
                    let expectedVols = liveDrive.volumes
                    guard let holder = freshInspection.holders.first(where: {
                        $0.category == .cliProcess && $0.instanceID == target.instanceID
                    }) else {
                        stopAttempts.append(StopAttemptResult(
                            pid: target.instanceID.pid, displayName: target.displayName, method: "SIGTERM",
                            status: .skippedIdentityChanged, detail: "Process exited, changed, or changed category before signal"
                        ))
                        continue
                    }
                    onProgress(.stopping(holder.displayName))
                    let attempt = controller.gracefullyTerminateProcess(
                        holder: holder, expectedInstance: target.instanceID, volumePaths: expectedVols.map(\.path), timeout: 5.0,
                        requireAppleSignedAllowlist: false,
                        verifyDriveStillValid: { [disk] in
                            guard case .present(let now) = disk.verifyAttachment(for: verifiedDrive) else { return false }
                            return now.topology == .singleStore && now.volumes == expectedVols
                        },
                        isCancelled: isCancelled
                    )
                    stopAttempts.append(attempt)
                }
            }
        }

        if isCancelled() {
            return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, freshInspection, nil, notes))
        }

        // Re-inspect after approved actions! If a Spotlight/QuickLook worker grabbed the drive
        // right as an app saved & quit, run a single verified read-only indexer stop pass.
        let postInspection = inspect(verifiedDrive, isCancelled: isCancelled)
        if autoStopSafeIndexers && !isCancelled() {
            _ = runSingleAutoStopPass(
                drive: verifiedDrive,
                inspection: postInspection,
                timeout: 5.0,
                signaledInstances: &signaledInstances,
                stopAttempts: &stopAttempts,
                isCancelled: isCancelled,
                onProgress: onProgress
            )
        }

        if isCancelled() {
            return .cancelled(makeReport(verifiedDrive, stopAttempts, nestedEjected, tmStopped, finderClosed, postInspection, nil, notes))
        }

        return finishWithBoundedEjectRetry(
            drive: verifiedDrive,
            lock: lock,
            stopAttempts: stopAttempts,
            nestedEjected: nestedEjected,
            tmStopped: tmStopped,
            finderClosed: finderClosed,
            initialInspection: postInspection,
            notes: notes,
            isCancelled: isCancelled,
            onProgress: onProgress
        )
    }

    // MARK: - Passive Wait ("Eject When Free")

    /// Pure passive wait that retries normal eject with monotonic backoff.
    /// NEVER signals processes automatically during waiting; stops immediately on permanent errors,
    /// disconnect, replacement, timeout, or cancellation; periodically tests a real non-force OS
    /// unmount even when lsof reports handles (so `O_EVTONLY` watchers cannot stall waiting forever).
    func waitAndEject(
        _ originalDrive: Drive,
        timeout: TimeInterval? = nil,
        isCancelled: () -> Bool = { false },
        onProgress: (EjectProgress) -> Void = { _ in }
    ) -> EjectOutcome {
        if inspector.currentEUID() == 0 {
            return .failed(.permissionDenied, "Cast Off refuses to run as root.", emptyReport(for: originalDrive))
        }

        let startTime = clock.now()
        let shortestWait = 2.0
        let longestBusyWait = 30.0
        let longestOSWait = 30.0
        let periodicProbeInterval = 30.0
        var waitInterval = shortestWait
        var lastOSAttemptTime = startTime
        var lastInspection: DriveInspection?

        while !isCancelled() {
            if let limit = timeout, (clock.now() - startTime) >= limit {
                // Keep passive-wait timeout reports diagnostic-only (osReportedBusy: false, no actionable remediation).
                return .timedOut(makeReport(originalDrive, [], [], false, false, lastInspection, nil, ["Timed out after \(Int(limit))s waiting for \(originalDrive.name) to become free."], osReportedBusy: false))
            }

            let verifiedDrive: Drive
            switch disk.verifyAttachment(for: originalDrive) {
            case .disconnected:
                return .disconnected(emptyReport(for: originalDrive))
            case .replaced:
                return .replaced(emptyReport(for: originalDrive, notes: ["Original drive was replaced while waiting."]))
            case .present(let refreshed):
                verifiedDrive = refreshed
            }

            guard verifiedDrive.identity.hasStrongIdentity else {
                return .failed(.unsupportedTopology, "Missing verified hardware identity.", emptyReport(for: verifiedDrive))
            }
            if verifiedDrive.isMultiStore {
                return .failed(.unsupportedTopology, "Multi-store container is not supported.", emptyReport(for: verifiedDrive))
            }

            let inspection = inspect(verifiedDrive, isCancelled: isCancelled)
            lastInspection = inspection
            if isCancelled() { break }

            // Re-check deadline AFTER inspection before starting any OS unmount mutation!
            if let limit = timeout, (clock.now() - startTime) >= limit {
                return .timedOut(makeReport(verifiedDrive, [], [], false, false, lastInspection, nil, ["Timed out after \(Int(limit))s waiting for \(verifiedDrive.name) to become free."], osReportedBusy: false))
            }

            let busyLocally = !inspection.holders.isEmpty
                || !inspection.nestedDiskImages.isEmpty
                || inspection.timeMachine.canSafelyOfferStop
            let dueForPeriodicOSEject = (clock.now() - lastOSAttemptTime) >= periodicProbeInterval

            if !busyLocally || dueForPeriodicOSEject {
                if let lock = disk.acquireLock(for: verifiedDrive) {
                    defer { lock.release() }
                    lastOSAttemptTime = clock.now()
                    onProgress(.ejecting)
                    switch attemptTwoPhaseEject(verifiedDrive, lock: lock, isCancelled: isCancelled, onProgress: onProgress) {
                    case .ejected:
                        return .ejected(makeReport(verifiedDrive, [], [], false, false, inspection, nil, []))
                    case .disconnected:
                        return .disconnected(makeReport(verifiedDrive, [], [], false, false, inspection, nil, []))
                    case .replaced:
                        return .replaced(makeReport(verifiedDrive, [], [], false, false, inspection, nil, []))
                    case .cancelled:
                        return .cancelled(makeReport(verifiedDrive, [], [], false, false, inspection, nil, []))
                    case .unmountedButEjectFailed(let fc, let msg):
                        return .unmountedButEjectFailed(fc, msg, makeReport(verifiedDrive, [], [], false, false, inspection, nil, []))
                    case .failed(let fc, let msg, let dissenter, _, let callbackPending):
                        if fc.isPermanentForPassiveWait {
                            return .failed(fc, msg, makeReport(verifiedDrive, [], [], false, false, inspection, nil, [], osReportedBusy: false, hadPendingTimeout: callbackPending))
                        }
                        if let d = dissenter {
                            let dName = d.nameOrPath.isEmpty ? "PID \(d.pid)" : URL(fileURLWithPath: d.nameOrPath).lastPathComponent
                            onProgress(.waiting("Waiting on \(dName)…"))
                        } else if !inspection.holders.isEmpty {
                            onProgress(.waiting("Waiting on \(inspection.holders.map(\.displayName).prefix(3).joined(separator: ", "))…"))
                        } else {
                            onProgress(.waiting("Waiting for macOS to release \(verifiedDrive.name)…"))
                        }
                        waitInterval = min(waitInterval * 2.0, busyLocally ? longestBusyWait : longestOSWait)
                    }
                } else {
                    onProgress(.waiting("Waiting for active eject operation…"))
                }
            } else {
                let names = inspection.holders.map(\.displayName)
                let summary: String
                if !names.isEmpty {
                    summary = "Waiting on \(names.prefix(3).joined(separator: ", "))…"
                } else if !inspection.nestedDiskImages.isEmpty {
                    summary = "Waiting on mounted disk image…"
                } else {
                    summary = "Waiting on Time Machine backup…"
                }
                onProgress(.waiting(summary))
                waitInterval = min(waitInterval * 1.5, longestBusyWait)
            }

            if let limit = timeout {
                let remaining = limit - (clock.now() - startTime)
                if remaining <= 0 {
                    return .timedOut(makeReport(verifiedDrive, [], [], false, false, lastInspection, nil, ["Timed out after \(Int(limit))s waiting for \(verifiedDrive.name) to become free."], osReportedBusy: false))
                }
                clock.sleep(seconds: min(waitInterval, remaining), isCancelled: isCancelled)
            } else {
                clock.sleep(seconds: waitInterval, isCancelled: isCancelled)
            }
        }

        return .cancelled(makeReport(originalDrive, [], [], false, false, lastInspection, nil, []))
    }

    // MARK: - Private Helpers

    private func isCooperativeProgress(_ status: StopStatus) -> Bool {
        status == .exited || status == .alreadyExited || status == .releasedVolume
    }

    /// Runs at most ONE automatic graceful stop pass for strictly verified read-only Apple stateless
    /// indexers — ONLY when the scan was complete and NO non-auto blockers remain. Never signals the
    /// same `ProcessInstanceID` twice and never loops on relaunched workers.
    private func runSingleAutoStopPass(
        drive: Drive,
        inspection: DriveInspection,
        timeout: TimeInterval,
        excludingApprovedInstanceIDs: Set<ProcessInstanceID> = [],
        signaledInstances: inout Set<ProcessInstanceID>,
        stopAttempts: inout [StopAttemptResult],
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void
    ) -> Bool {
        guard inspection.scanCompleteness == .completeForCurrentUser else { return false }
        guard inspection.nestedDiskImages.isEmpty else { return false }
        guard !inspection.timeMachine.canSafelyOfferStop else { return false }

        let autoStoppable = inspection.holders.filter(\.isAutoStoppable)
        guard !autoStoppable.isEmpty else { return false }

        // Only auto-stop if EVERY remaining non-approved holder is auto-stoppable.
        let nonAutoHolders = inspection.holders.filter { holder in
            if holder.isAutoStoppable { return false }
            if let inst = holder.instanceID, excludingApprovedInstanceIDs.contains(inst) {
                return false
            }
            return true
        }
        guard nonAutoHolders.isEmpty else { return false }

        guard case .present(let liveDrive) = disk.verifyAttachment(for: drive),
              liveDrive.topology == .singleStore
        else { return false }
        let expectedVols = liveDrive.volumes
        let paths = expectedVols.map(\.path)
        var anyProgress = false
        for h in autoStoppable {
            if isCancelled() { break }
            guard let inst = h.instanceID, signaledInstances.insert(inst).inserted else { continue }
            onProgress(.stopping(h.displayName))
            let attempt = controller.gracefullyTerminateProcess(
                holder: h,
                expectedInstance: inst,
                volumePaths: paths,
                timeout: timeout,
                requireAppleSignedAllowlist: true,
                verifyDriveStillValid: { [disk] in
                    guard case .present(let now) = disk.verifyAttachment(for: drive) else { return false }
                    return now.topology == .singleStore && now.volumes == expectedVols
                },
                isCancelled: isCancelled
            )
            stopAttempts.append(attempt)
            if isCooperativeProgress(attempt.status) {
                anyProgress = true
            }
        }
        return anyProgress
    }

    private func executeStopTimeMachineBackup(
        for drive: Drive,
        timeout: TimeInterval,
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void,
        notes: inout [String]
    ) -> Bool {
        guard case .present(let liveDrive) = disk.verifyAttachment(for: drive),
              liveDrive.topology == .singleStore,
              !liveDrive.volumes.isEmpty
        else {
            notes.append("Skipped stopping Time Machine: drive attachment changed.")
            return false
        }
        let expectedVols = liveDrive.volumes
        let liveTM = inspector.queryTimeMachineState(volumePaths: expectedVols.map(\.path), isCancelled: isCancelled)
        guard liveTM.canSafelyOfferStop else {
            notes.append("Skipped stopping Time Machine: active backup is not confirmed on \(liveDrive.name).")
            return false
        }
        // Re-verify drive attachment & volume inventory AFTER slow tmutil queries immediately before dispatch!
        guard case .present(let postProbe) = disk.verifyAttachment(for: drive),
              postProbe.topology == .singleStore,
              postProbe.volumes == expectedVols
        else {
            notes.append("Skipped stopping Time Machine: drive attachment changed during verification.")
            return false
        }
        onProgress(.stopping("Time Machine backup"))
        let tm = controller.stopTimeMachineBackup(timeout: timeout, isCancelled: isCancelled)
        if let err = tm.error { notes.append("Time Machine: \(err)") }
        return tm.stopped
    }

    private func executeCloseFinderWindows(
        for drive: Drive,
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void,
        notes: inout [String]
    ) -> Bool {
        guard case .present(let liveDrive) = disk.verifyAttachment(for: drive),
              liveDrive.topology == .singleStore,
              !liveDrive.volumes.isEmpty
        else {
            notes.append("Skipped closing Finder windows: drive attachment changed.")
            return false
        }
        let expectedVols = liveDrive.volumes
        let paths = expectedVols.map(\.path)
        let freshScan = inspector.scanOpenFiles(onVolumePaths: paths, isCancelled: isCancelled)
        guard freshScan.completeness == .completeForCurrentUser else {
            notes.append("Skipped closing Finder windows: could not complete fresh scan to rule out an active Finder copy.")
            return false
        }
        let uid = inspector.currentUID()
        for proc in freshScan.processes {
            let live = inspector.inspectProcess(pid: proc.pid, fallbackName: proc.command)
            let h = classifyHolder(
                pid: proc.pid, info: live, fallbackName: proc.command,
                fallbackUID: proc.uid, handles: proc.handles, source: .lsof, currentUID: uid
            )
            if h.category == .finderCopy {
                notes.append("Skipped closing Finder windows: a Finder file copy is now in progress.")
                return false
            }
            if h.category == .finder && !h.handles.allSatisfy(\.isAffirmativelyNonWriting) {
                notes.append("Skipped closing Finder windows: Finder has a write or unverified handle on this drive.")
                return false
            }
        }
        // Re-verify drive attachment & volume inventory AFTER slow lsof scan immediately before AppleScript!
        guard case .present(let postProbe) = disk.verifyAttachment(for: drive),
              postProbe.topology == .singleStore,
              postProbe.volumes == expectedVols
        else {
            notes.append("Skipped closing Finder windows: drive attachment changed during verification.")
            return false
        }
        onProgress(.stopping("Finder windows"))
        let f = controller.closeFinderWindows(onVolumePaths: paths, isCancelled: isCancelled)
        if let err = f.error { notes.append("Finder: \(err)") }
        return f.closed
    }

    /// Bounded normal two-phase eject settle retries (up to 3 attempts with short backoff,
    /// zero re-signaling) so apps/workers that just exited finish releasing kernel vnodes.
    private func finishWithBoundedEjectRetry(
        drive: Drive,
        lock: DiskLockToken,
        stopAttempts: [StopAttemptResult],
        nestedEjected: [String],
        tmStopped: Bool,
        finderClosed: Bool,
        initialInspection: DriveInspection,
        notes: [String],
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void
    ) -> EjectOutcome {
        let backoffDelays: [TimeInterval] = [0.0, 0.5, 1.5]
        var lastFailureClass: EjectFailureClass = .busy
        var lastMessage = ""
        var lastDissenter: DissenterHint?
        var lastOSReportedBusy = false

        retryLoop: for (index, delay) in backoffDelays.enumerated() {
            if delay > 0 {
                clock.sleep(seconds: delay, isCancelled: isCancelled)
            }
            if isCancelled() {
                return .cancelled(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            }

            onProgress(.ejecting)
            switch attemptTwoPhaseEject(drive, lock: lock, isCancelled: isCancelled, onProgress: onProgress) {
            case .ejected:
                return .ejected(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            case .disconnected:
                return .disconnected(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            case .replaced:
                return .replaced(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            case .cancelled:
                return .cancelled(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            case .unmountedButEjectFailed(let fc, let msg):
                return .unmountedButEjectFailed(fc, msg, makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
            case .failed(let fc, let msg, let dissenter, let osBusy, let callbackPending):
                lastFailureClass = fc
                lastMessage = msg
                lastDissenter = dissenter
                lastOSReportedBusy = osBusy
                if callbackPending {
                    // Return immediately so a concurrent cancellation can never overwrite a pending DA timeout.
                    return .failed(
                        fc, msg,
                        makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes, osReportedBusy: false, hadPendingTimeout: true)
                    )
                }
                if !fc.isRemediationEligible || index == backoffDelays.count - 1 {
                    break retryLoop
                }
            }
        }

        if isCancelled() {
            return .cancelled(makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, initialInspection, nil, notes))
        }
        let refreshed = inspect(drive, dissenter: lastDissenter, isCancelled: isCancelled)
        let rem: AvailableRemediation? = lastOSReportedBusy
            ? buildRemediation(from: refreshed, isBusyResult: true)
            : nil
        if lastFailureClass.isRemediationEligible {
            return .blocked(lastFailureClass, lastMessage, makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, refreshed, rem, notes, osReportedBusy: lastOSReportedBusy))
        }
        return .failed(lastFailureClass, lastMessage, makeReport(drive, stopAttempts, nestedEjected, tmStopped, finderClosed, refreshed, nil, notes, osReportedBusy: false))
    }

    /// Read-only post-teardown reconciliation for any outcome whose DA request timed out.
    /// Runs even when teardown finished before the caller entered a wait loop. Never infers
    /// `.ejected` from teardown alone; switches exhaustively on the settled attachment state so
    /// every settled outcome accurately reports that the pending macOS request has finished.
    func reconcilePendingTimeoutOutcome(_ outcome: EjectOutcome, originalDrive: Drive) -> EjectOutcome {
        let existingReport: EjectReport
        let pendingDrive: Drive
        switch outcome {
        case .failed(_, _, let r) where r.hadPendingTimeout:
            existingReport = r
            pendingDrive = r.pendingRecoveryDrive ?? r.drive
        default:
            return outcome
        }

        let isNested = (pendingDrive.id != originalDrive.id) || (pendingDrive.nestedParentDriveName != nil)
        let outerName = pendingDrive.nestedParentDriveName ?? originalDrive.name
        let outerSuffix = isNested ? " Outer drive \(outerName) was not ejected." : ""
        let targetLabel = isNested ? "nested disk image \(pendingDrive.name)" : pendingDrive.name

        func makeReconciledReport(drive: Drive, recoveryDrive: Drive?, extraNote: String) -> EjectReport {
            EjectReport(
                drive: drive,
                stopAttempts: existingReport.stopAttempts,
                nestedImagesEjected: existingReport.nestedImagesEjected,
                timeMachineStopped: existingReport.timeMachineStopped,
                finderWindowsClosed: existingReport.finderWindowsClosed,
                osReportedBusy: false,
                hadPendingTimeout: true,
                pendingRecoveryDrive: recoveryDrive,
                inspection: existingReport.inspection,
                availableRemediation: nil,
                notes: existingReport.notes + [extraNote]
            )
        }

        let strictTarget = pendingDrive.with(identity: pendingDrive.identity.requiringExactAttachment())
        guard strictTarget.identity.hasStrongIdentity else {
            let msg = "The pending macOS request finished, but the exact attachment of \(targetLabel) could not be verified (missing attachment timestamp). Check Disk Utility before unplugging.\(outerSuffix)"
            return .failed(
                .timedOut,
                msg,
                makeReconciledReport(drive: existingReport.drive, recoveryDrive: isNested ? pendingDrive : nil, extraNote: msg)
            )
        }
        switch disk.verifyAttachment(for: strictTarget) {
        case .disconnected:
            let note = "The pending macOS request finished and \(targetLabel) is no longer attached.\(outerSuffix)"
            return .disconnected(makeReconciledReport(
                drive: pendingDrive,
                recoveryDrive: isNested ? pendingDrive : existingReport.pendingRecoveryDrive,
                extraNote: note
            ))

        case .replaced(let replacement):
            let detail = (replacement.id == pendingDrive.id)
                ? "\(pendingDrive.id) is now occupied by a different disk"
                : "\(targetLabel) is no longer attached and another disk (\(replacement.id)) mounted at its volume path"
            let note = "The pending macOS request finished, and \(detail).\(outerSuffix)"
            return .replaced(makeReconciledReport(
                drive: pendingDrive,
                recoveryDrive: isNested ? pendingDrive : existingReport.pendingRecoveryDrive,
                extraNote: note
            ))

        case .present(let liveAfter):
            if liveAfter.topology == .unknown {
                let msg = "The pending macOS request finished, but the current state of \(targetLabel) could not be verified. Check Disk Utility before unplugging.\(outerSuffix)"
                return .failed(
                    .timedOut,
                    msg,
                    makeReconciledReport(drive: existingReport.drive, recoveryDrive: liveAfter, extraNote: msg)
                )
            }
            if liveAfter.volumes.isEmpty && liveAfter.topology == .singleStore {
                let msg = "The pending macOS request finished leaving \(targetLabel) unmounted but still attached.\(outerSuffix)"
                return .unmountedButEjectFailed(
                    .timedOut,
                    msg,
                    makeReconciledReport(drive: existingReport.drive, recoveryDrive: liveAfter, extraNote: msg)
                )
            }
            if liveAfter.volumes.isEmpty {
                let msg = "The pending macOS request finished leaving \(targetLabel) unmounted but still attached. Because it uses a multi-store container, Cast Off will not retry physical eject automatically — check Disk Utility before unplugging.\(outerSuffix)"
                return .failed(
                    .timedOut,
                    msg,
                    makeReconciledReport(drive: existingReport.drive, recoveryDrive: isNested ? liveAfter : nil, extraNote: msg)
                )
            }
            let msg = "The pending macOS request finished, and \(targetLabel) is still mounted. Do not unplug.\(outerSuffix)"
            return .failed(
                .timedOut,
                msg,
                makeReconciledReport(drive: existingReport.drive, recoveryDrive: isNested ? liveAfter : nil, extraNote: msg)
            )
        }
    }

    private enum NestedImageEjectResult {
        case ejected
        case pendingTimeout(innerDrive: Drive, message: String)
        case unmountedNeedsEject(innerDrive: Drive, message: String)
        case failedOrSkipped
    }

    private func ejectNestedImage(
        _ img: NestedDiskImage,
        parentDriveName: String,
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void,
        notes: inout [String]
    ) -> NestedImageEjectResult {
        guard let identity = img.attachedIdentity, identity.hasStrongIdentity else {
            notes.append("Skipped nested image \(URL(fileURLWithPath: img.imagePath).lastPathComponent): could not verify attached disk identity.")
            return .failedOrSkipped
        }
        let nestedDrive = Drive(
            id: img.attachedWholeDiskBSD,
            identity: identity.requiringExactAttachment(),
            volumes: img.mountPoints.map { mp in
                Volume(name: URL(fileURLWithPath: mp).lastPathComponent, path: mp, bsdName: "", volumeUUID: nil, fsidVal0: 0, fsidVal1: 0)
            },
            mediaName: URL(fileURLWithPath: img.imagePath).lastPathComponent,
            protocolName: "Disk Image",
            topology: .singleStore,
            isDiskImage: true,
            nestedParentDriveName: parentDriveName
        )
        guard let innerLock = disk.acquireLock(for: nestedDrive) else {
            notes.append("Skipped nested image \(URL(fileURLWithPath: img.imagePath).lastPathComponent): another Cast Off operation is already working on it.")
            return .failedOrSkipped
        }
        defer { innerLock.release() }

        onProgress(.stopping("disk image \(URL(fileURLWithPath: img.imagePath).lastPathComponent)"))
        switch attemptTwoPhaseEject(nestedDrive, lock: innerLock, isCancelled: isCancelled, onProgress: { _ in }) {
        case .ejected, .disconnected:
            return .ejected
        case .unmountedButEjectFailed(_, let msg):
            notes.append("Unmounted nested image \(img.imagePath) but eject failed: \(msg)")
            return .unmountedNeedsEject(innerDrive: nestedDrive, message: "Nested disk image \(nestedDrive.name) unmounted, but physical eject failed: \(msg)")
        case .failed(let fc, let msg, _, _, let callbackPending):
            if fc == .timedOut || callbackPending {
                notes.append("Timed out ejecting nested image \(img.imagePath): \(msg)")
                return .pendingTimeout(innerDrive: nestedDrive, message: "Timed out ejecting nested disk image \(nestedDrive.name): \(msg)")
            }
            notes.append("Nested image \(img.imagePath) is still in use: \(msg)")
            return .failedOrSkipped
        case .replaced:
            notes.append("Nested image \(img.imagePath) attachment changed before eject.")
            return .failedOrSkipped
        case .cancelled:
            return .failedOrSkipped
        }
    }

    // MARK: - Two-Phase Attachment-Bound Unmount + Eject

    private enum TwoPhaseResult {
        case ejected
        case disconnected
        case replaced
        case cancelled
        case unmountedButEjectFailed(EjectFailureClass, String)
        case failed(EjectFailureClass, String, DissenterHint?, osReportedBusy: Bool, callbackPending: Bool)
    }

    private func attemptTwoPhaseEject(
        _ originalDrive: Drive,
        lock: DiskLockToken,
        isCancelled: () -> Bool,
        onProgress: (EjectProgress) -> Void
    ) -> TwoPhaseResult {
        if isCancelled() { return .cancelled }

        let liveDrive: Drive
        switch disk.verifyAttachment(for: originalDrive) {
        case .disconnected: return .disconnected
        case .replaced: return .replaced
        case .present(let d): liveDrive = d
        }

        guard liveDrive.identity.hasStrongIdentity, !liveDrive.isMultiStore else {
            return .failed(.unsupportedTopology, "Drive topology is unsupported or identity cannot be verified.", nil, osReportedBusy: false, callbackPending: false)
        }

        onProgress(.inFlightEject)
        let unmountResult = disk.unmountWholeDisk(for: liveDrive, lock: lock)

        if !unmountResult.succeeded {
            if unmountResult.callbackPending {
                return .failed(unmountResult.failureClass ?? .timedOut, unmountResult.details, nil, osReportedBusy: false, callbackPending: true)
            }
            switch disk.verifyAttachment(for: originalDrive) {
            case .disconnected: return .disconnected
            case .replaced: return .replaced
            case .present(let postState):
                if postState.topology != .singleStore || !postState.volumes.isEmpty {
                    let fc = unmountResult.failureClass ?? .unknown
                    return .failed(fc, unmountResult.details, unmountResult.dissenter, osReportedBusy: fc.isRemediationEligible, callbackPending: false)
                }
            }
        }

        let postUnmountDrive: Drive
        switch disk.verifyAttachment(for: originalDrive) {
        case .disconnected: return .disconnected
        case .replaced: return .replaced
        case .present(let d): postUnmountDrive = d
        }

        guard postUnmountDrive.volumes.isEmpty else {
            return .failed(.busy, "At least one volume on \(postUnmountDrive.name) is still mounted.", nil, osReportedBusy: false, callbackPending: false)
        }
        guard postUnmountDrive.identity.hasStrongIdentity, postUnmountDrive.topology == .singleStore else {
            return .failed(.unsupportedTopology, "Drive topology changed or could not be verified before physical eject.", nil, osReportedBusy: false, callbackPending: false)
        }

        let ejectResult = disk.ejectWholeDisk(for: postUnmountDrive, lock: lock)
        if ejectResult.succeeded {
            return .ejected
        }
        if ejectResult.callbackPending {
            return .failed(ejectResult.failureClass ?? .timedOut, ejectResult.details, nil, osReportedBusy: false, callbackPending: true)
        }

        switch disk.verifyAttachment(for: originalDrive) {
        case .disconnected:
            return .disconnected
        case .replaced:
            return .replaced
        case .present(let afterEject):
            if afterEject.volumes.isEmpty && afterEject.topology == .singleStore {
                return .unmountedButEjectFailed(ejectResult.failureClass ?? .unknown, ejectResult.details)
            }
            return .failed(ejectResult.failureClass ?? .unknown, ejectResult.details, nil, osReportedBusy: false, callbackPending: false)
        }
    }

    private func emptyReport(for drive: Drive, notes: [String] = []) -> EjectReport {
        EjectReport(
            drive: drive,
            stopAttempts: [],
            nestedImagesEjected: [],
            timeMachineStopped: false,
            finderWindowsClosed: false,
            inspection: nil,
            availableRemediation: nil,
            notes: notes
        )
    }

    private func makeReport(
        _ drive: Drive,
        _ stopAttempts: [StopAttemptResult],
        _ nestedEjected: [String],
        _ tmStopped: Bool,
        _ finderClosed: Bool,
        _ inspection: DriveInspection?,
        _ remediation: AvailableRemediation?,
        _ notes: [String],
        osReportedBusy: Bool = false,
        hadPendingTimeout: Bool = false,
        pendingRecoveryDrive: Drive? = nil
    ) -> EjectReport {
        EjectReport(
            drive: drive,
            stopAttempts: stopAttempts,
            nestedImagesEjected: nestedEjected,
            timeMachineStopped: tmStopped,
            finderWindowsClosed: finderClosed,
            osReportedBusy: osReportedBusy,
            hadPendingTimeout: hadPendingTimeout,
            pendingRecoveryDrive: pendingRecoveryDrive,
            inspection: inspection,
            availableRemediation: remediation,
            notes: notes
        )
    }
}
