import AppKit
import Darwin
import Foundation
import ServiceManagement

// Suppress SIGPIPE process-wide so a closed stdout/stderr capture pipe (e.g. from a supervisor)
// can NEVER kill Cast Off while it holds locks for a pending macOS Disk Arbitration request.
signal(SIGPIPE, SIG_IGN)

private func writeStderr(_ message: String) {
    let bytes = Array((message + "\n").utf8)
    bytes.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < bytes.count {
            let written = Darwin.write(STDERR_FILENO, base.advanced(by: offset), bytes.count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                // Ignore EPIPE / EBADF cleanly without terminating.
                return
            }
            if written == 0 { return }
            offset += written
        }
    }
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private func printUsage() {
    let text = """
    Cast Off \(AppInfo.version) — safely untie and eject external drives on macOS.

    Usage:
      CastOff                              Launch the menu bar app
      CastOff --list [--json]              List external drives and inspected holders
      CastOff --inspect [--] <target> [--json]  Inspect a single drive without making changes
      CastOff --eject [--] <target> [options]   Eject a drive (volume name, mount path, or disk ID)
      CastOff --login on|off|status        Manage Start at Login
      CastOff --version                    Show version
      CastOff --help                       Show this help

    Eject options:
      --dry-run               Inspect and report what would happen without acting
      --no-auto-stop          Do not automatically stop verified Apple stateless indexers
      --quit-apps             Gracefully quit GUI apps holding the drive (preserves Save dialogs)
      --stop-analysis         Gracefully stop Apple background & Photos services (SIGTERM; alias: --stop-apple-services)
      --stop-cli              Gracefully stop user-owned non-shell CLI processes (SIGTERM)
      --eject-nested-images   Eject mounted disk images backed by files on the drive first
      --stop-backup           Stop whichever Time Machine backup is active (global tmutil stopbackup, verified on this drive first)
      --close-finder          Ask Finder to close windows pointing at this drive
      --eject-only            Retry physical eject ONLY on an already-unmounted disk (refuses if mounted)
      --expect-identity <tok> Require matching attachment identity token (used for safe retries)
      --wait                  Passively wait until the drive is free, then eject (no auto-signals)
      --timeout <seconds>     Wait timeout in seconds (default: 300; 0 for no timeout)
      --json                  Emit structured JSON output

    Exit codes:
      0   Success / ejected
      1   Failed (I/O, permission, topology, or drive not found)
      2   Blocked (still in use; nothing unsafe was done)
      3   Disconnected or replaced before eject completed
      4   Volumes unmounted, but physical eject failed (NOT safe to unplug)
      5   Timed out waiting
      64  Usage / invalid arguments / ambiguous target
      77  Refused (e.g. running as root)
    """
    print(text)
}

private func formatInspection(_ inspection: DriveInspection) {
    let d = inspection.drive
    let proto = d.protocolName.map { " [\($0)]" } ?? ""
    print("\(d.name)  physical disk: \(d.id)\(proto)")
    for vol in d.volumes {
        let capNote = vol.storageSummary.map { ", \($0)" } ?? ""
        print("  volume: \(vol.name) (\(vol.path), \(vol.bsdName)\(capNote))")
    }
    if d.isMultiStore {
        print("  warning: multi-disk APFS/RAID container (not eligible for automatic eject)")
    }
    if inspection.scanCompleteness != .completeForCurrentUser {
        print("  scan: \(inspection.scanCompleteness.rawValue)")
    }
    for img in inspection.nestedDiskImages {
        print("  nested disk image: \(img.imagePath) -> \(img.attachedWholeDiskBSD)")
    }
    if inspection.timeMachine.canSafelyOfferStop {
        print("  time machine: active backup confirmed targeting this drive")
    } else if inspection.timeMachine.status == .runningOtherOrUnconfirmedTarget {
        print("  time machine: backup running (not confirmed targeting this drive)")
    }
    if inspection.holders.isEmpty {
        print("  holders: none visible to current user")
    } else {
        for h in inspection.holders {
            let writeTag = h.hasOpenWrites ? " [writing]" : ""
            let sample = h.samplePaths.first.map { " (\($0))" } ?? ""
            let policyTag = h.isAutoStoppable ? "auto-stop verified indexer" : h.category.rawValue
            print("  \(h.displayName) (PID \(h.pid)): \(policyTag)\(writeTag)\(sample)")
        }
    }
}

private func reportOutcome(_ outcome: EjectOutcome, json: Bool, ejectOnly: Bool = false) -> Int32 {
    if json {
        struct JSONOutcome: Encodable {
            let status: String
            let exitCode: Int32
            let failureClass: EjectFailureClass?
            let message: String?
            let report: EjectReport
        }
        let payload: JSONOutcome
        switch outcome {
        case .ejected(let r):
            let msg: String
            switch r.drive.mediaKind {
            case .physical:
                msg = "Safe to unplug."
            case .diskImage:
                if let parent = r.drive.nestedParentDriveName {
                    msg = "Disk image detached. Eject \(parent) separately before unplugging."
                } else if ejectOnly {
                    msg = "Disk image detached. If this image was mounted from an external drive, eject that drive separately before unplugging."
                } else {
                    msg = "Disk image detached."
                }
            case .unknown:
                msg = "Ejected."
            }
            payload = JSONOutcome(status: "ejected", exitCode: outcome.exitCode.rawValue, failureClass: nil, message: msg, report: r)
        case .dryRunClear(let r):
            payload = JSONOutcome(status: "dry_run_clear", exitCode: outcome.exitCode.rawValue, failureClass: nil, message: "Dry run only — drive is still mounted. Do not unplug.", report: r)
        case .dryRunUncertain(let r):
            payload = JSONOutcome(status: "dry_run_uncertain", exitCode: outcome.exitCode.rawValue, failureClass: .unknown, message: "Dry run only — scan was incomplete; drive is still mounted. Do not unplug.", report: r)
        case .disconnected(let r):
            let msg = (r.hadPendingTimeout ? r.notes.last : nil) ?? "Drive disconnected before eject completed."
            payload = JSONOutcome(status: "disconnected", exitCode: outcome.exitCode.rawValue, failureClass: .disconnected, message: msg, report: r)
        case .replaced(let r):
            let msg = (r.hadPendingTimeout ? r.notes.last : nil) ?? "Drive was replaced by another disk."
            payload = JSONOutcome(status: "replaced", exitCode: outcome.exitCode.rawValue, failureClass: .replaced, message: msg, report: r)
        case .blocked(let fc, let msg, let r):
            payload = JSONOutcome(status: "blocked", exitCode: outcome.exitCode.rawValue, failureClass: fc, message: msg, report: r)
        case .unmountedButEjectFailed(let fc, let msg, let r):
            payload = JSONOutcome(status: "unmounted_but_eject_failed", exitCode: outcome.exitCode.rawValue, failureClass: fc, message: msg, report: r)
        case .failed(let fc, let msg, let r):
            payload = JSONOutcome(status: "failed", exitCode: outcome.exitCode.rawValue, failureClass: fc, message: msg, report: r)
        case .timedOut(let r):
            payload = JSONOutcome(status: "timed_out", exitCode: outcome.exitCode.rawValue, failureClass: .timedOut, message: "Timed out waiting for drive.", report: r)
        case .cancelled(let r):
            payload = JSONOutcome(status: "cancelled", exitCode: outcome.exitCode.rawValue, failureClass: nil, message: "Operation cancelled.", report: r)
        }
        printJSON(payload)
        return outcome.exitCode.rawValue
    }

    switch outcome {
    case .ejected(let r):
        let exited = r.exitedNames.isEmpty ? "nothing" : r.exitedNames.joined(separator: ", ")
        switch r.drive.mediaKind {
        case .diskImage:
            print("Detached disk image \(r.drive.name). Exited cleanly: \(exited).")
            if let parent = r.drive.nestedParentDriveName {
                print("  Note: eject \(parent) separately before unplugging.")
            } else if ejectOnly {
                print("  Note: if this image was mounted from an external drive, eject that drive separately before unplugging.")
            }
        case .physical, .unknown:
            print("Ejected \(r.drive.name). Exited cleanly: \(exited).")
        }
        if !r.releasedNames.isEmpty {
            print("  Released drive before signal: \(r.releasedNames.joined(separator: ", "))")
        }
        for img in r.nestedImagesEjected {
            print("  Ejected nested disk image: \(img)")
        }
        if r.timeMachineStopped { print("  Stopped active Time Machine backup.") }
        if r.finderWindowsClosed { print("  Closed Finder windows.") }
        for note in r.notes { print("  Note: \(note)") }
        return ExitCode.success.rawValue

    case .dryRunClear(let r):
        print("Dry run: \(r.drive.name) has no user-visible blockers. Drive is still mounted (do not unplug).")
        for note in r.notes { print("  Note: \(note)") }
        return ExitCode.success.rawValue

    case .dryRunUncertain(let r):
        print("Dry run: open-file scan for \(r.drive.name) was incomplete. Drive is still mounted (do not unplug).")
        for note in r.notes { print("  Note: \(note)") }
        return ExitCode.blocked.rawValue

    case .disconnected(let r):
        if r.hadPendingTimeout, let note = r.notes.last {
            print("Disconnected: \(note)")
        } else {
            print("Disconnected: \(r.drive.name) disappeared before eject completed.")
            for note in r.notes { print("  Note: \(note)") }
        }
        return ExitCode.disconnected.rawValue

    case .replaced(let r):
        if r.hadPendingTimeout, let note = r.notes.last {
            print("Aborted: \(note)")
        } else {
            print("Aborted: \(r.drive.name) was replaced by another disk.")
            for note in r.notes { print("  Note: \(note)") }
        }
        return ExitCode.disconnected.rawValue

    case .blocked(_, let details, let r):
        let names = r.inspection?.holders.map(\.displayName) ?? []
        if !names.isEmpty {
            print("In use by: \(names.joined(separator: ", ")).")
        } else if let imgs = r.inspection?.nestedDiskImages, !imgs.isEmpty {
            print("In use by nested disk image(s): \(imgs.map(\.imagePath).joined(separator: ", ")).")
        } else if r.inspection?.timeMachine.canSafelyOfferStop == true {
            print("In use by active Time Machine backup.")
        } else {
            print("Blocked: \(details)")
        }
        if !r.exitedNames.isEmpty {
            print("  Exited cleanly: \(r.exitedNames.joined(separator: ", "))")
        }
        if !r.releasedNames.isEmpty {
            print("  Released drive: \(r.releasedNames.joined(separator: ", "))")
        }
        if !r.stayedOpenNames.isEmpty {
            print("  Stayed open: \(r.stayedOpenNames.joined(separator: ", "))")
        }
        let skipped = r.stopAttempts.filter { $0.status == .skippedIdentityChanged || $0.status == .probeFailed }
        if !skipped.isEmpty {
            print("  Skipped / could not verify: \(skipped.map(\.displayName).joined(separator: ", "))")
        }
        if let inspection = r.inspection {
            for h in inspection.holders {
                print("  - \(h.displayName) (PID \(h.pid)): \(h.guidance)")
            }
            for img in inspection.nestedDiskImages {
                print("  - Nested image \(img.imagePath) (\(img.attachedWholeDiskBSD)); use --eject-nested-images to eject it first.")
            }
        }
        for note in r.notes { print("  Note: \(note)") }
        return ExitCode.blocked.rawValue

    case .unmountedButEjectFailed(_, let details, let r):
        let recoveryDrive = r.pendingRecoveryDrive ?? r.drive
        print("Unmounted volumes on \(recoveryDrive.name), but physical eject failed (NOT safe to unplug): \(details)")
        if let token = recoveryDrive.identity.retryToken {
            print("  Retry physical eject safely: CastOff --eject \(recoveryDrive.id) --eject-only --expect-identity \(token)")
        } else {
            print("  Verify the physical disk in Disk Utility before retrying eject.")
        }
        return ExitCode.unmountedButEjectFailed.rawValue

    case .failed(_, let details, let r):
        print("Couldn't eject \(r.drive.name): \(details)")
        if !r.exitedNames.isEmpty {
            print("  Exited cleanly before failure: \(r.exitedNames.joined(separator: ", "))")
        }
        return ExitCode.failed.rawValue

    case .timedOut(let r):
        print("Timed out waiting for \(r.drive.name) to become free.")
        return ExitCode.timedOut.rawValue

    case .cancelled(let r):
        print("Cancelled eject of \(r.drive.name).")
        return ExitCode.failed.rawValue
    }
}

// MARK: - Entrypoint

switch parseCLIArguments(CommandLine.arguments) {
case .failure(let err):
    if case .message(let msg) = err {
        writeStderr("Error: \(msg)")
    }
    exit(ExitCode.usage.rawValue)

case .success(.help):
    printUsage()
    exit(ExitCode.success.rawValue)

case .success(.version):
    print("Cast Off \(AppInfo.version)")
    exit(ExitCode.success.rawValue)

case .success(.gui):
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.accessory)
    application.run()

case .success(.list(let json)):
    if geteuid() == 0 {
        writeStderr("Error: Cast Off refuses to run as root.")
        exit(ExitCode.refused.rawValue)
    }
    let engine = EjectEngine()
    let drives = engine.disk.mountedExternalDrives()
    let inspections = drives.map { engine.inspect($0) }
    if json {
        printJSON(inspections)
    } else if inspections.isEmpty {
        print("No external drives mounted.")
    } else {
        for inspection in inspections {
            formatInspection(inspection)
        }
    }
    exit(ExitCode.success.rawValue)

case .success(.inspect(let target, let json)):
    if geteuid() == 0 {
        writeStderr("Error: Cast Off refuses to run as root.")
        exit(ExitCode.refused.rawValue)
    }
    let engine = EjectEngine()
    let drives = engine.disk.mountedExternalDrives()
    switch resolveTarget(target, in: drives) {
    case .notFound:
        writeStderr("No external drive matching '\(target)'.")
        exit(ExitCode.failed.rawValue)
    case .ambiguous(let matches):
        writeStderr("Ambiguous target '\(target)'. Specify one of these disk IDs or mount paths:")
        for d in matches {
            writeStderr("  \(d.id): \(d.volumes.map(\.path).joined(separator: ", "))")
        }
        exit(ExitCode.usage.rawValue)
    case .matched(let drive):
        let inspection = engine.inspect(drive)
        if json {
            printJSON(inspection)
        } else {
            formatInspection(inspection)
        }
        exit(ExitCode.success.rawValue)
    }

case .success(.eject(let target, let expectIdentity, let ejectOnly, let options, let wait, let waitTimeout, let json)):
    if geteuid() == 0 {
        writeStderr("Error: Cast Off refuses to run as root.")
        exit(ExitCode.refused.rawValue)
    }
    let engine = EjectEngine()
    let drives = engine.disk.mountedExternalDrives()
    let resolvedDrive: Drive
    switch resolveTarget(target, in: drives) {
    case .notFound:
        let cleanedBSD = target.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/dev/", with: "")
        if let unmounted = engine.disk.resolveUnmountedDrive(forBSDName: cleanedBSD) {
            resolvedDrive = unmounted
        } else {
            writeStderr("No external drive matching '\(target)'.")
            exit(ExitCode.failed.rawValue)
        }
    case .ambiguous(let matches):
        writeStderr("Ambiguous target '\(target)'. Specify one of these disk IDs or mount paths:")
        for d in matches {
            writeStderr("  \(d.id): \(d.volumes.map(\.path).joined(separator: ", "))")
        }
        exit(ExitCode.usage.rawValue)
    case .matched(let drive):
        resolvedDrive = drive
    }

    if let expectedToken = expectIdentity {
        guard resolvedDrive.identity.matchesRetryToken(expectedToken) else {
            let rep = EjectReport(
                drive: resolvedDrive, stopAttempts: [], nestedImagesEjected: [],
                timeMachineStopped: false, finderWindowsClosed: false,
                inspection: nil, availableRemediation: nil,
                notes: ["Current disk at \(resolvedDrive.id) does not match --expect-identity \(expectedToken)."]
            )
            exit(reportOutcome(.replaced(rep), json: json))
        }
    }

    let drive = expectIdentity != nil
        ? resolvedDrive.with(identity: resolvedDrive.identity.requiringExactAttachment())
        : resolvedDrive

    do {
        // Handle BOTH SIGINT and SIGTERM cooperatively from before submission through
        // pending-request teardown so an ordinary supervisor SIGTERM cannot abruptly drop
        // locks while macOS still owns an in-flight Disk Arbitration request.
        // (SIGKILL or an explicit second SIGINT during the pending wait cannot preserve locks.)
        let cancelled = CancellationToken()
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        let sigIntSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTermSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        sigIntSource.setEventHandler { cancelled.cancel() }
        sigTermSource.setEventHandler { cancelled.cancel() }
        sigIntSource.resume()
        sigTermSource.resume()

        let progressHandler: (EjectProgress) -> Void = { progress in
            guard !json else { return }
            switch progress {
            case .waiting(let msg):
                writeStderr(msg)
            case .stopping(let target):
                writeStderr("Nicely stopping \(target)…")
            default:
                break
            }
        }

        let outcome: EjectOutcome
        if ejectOnly {
            outcome = engine.performPhysicalEjectOnly(
                drive,
                isCancelled: { cancelled.isCancelled },
                onProgress: progressHandler
            )
        } else if wait && !options.dryRun {
            outcome = engine.waitAndEject(
                drive,
                timeout: waitTimeout,
                isCancelled: { cancelled.isCancelled },
                onProgress: progressHandler
            )
        } else {
            outcome = engine.performEject(
                drive,
                options: options,
                isCancelled: { cancelled.isCancelled },
                onProgress: progressHandler
            )
        }
        sigIntSource.cancel()
        sigTermSource.cancel()

        var finalOutcome = outcome
        let outcomeHadPendingTimeout: Bool = {
            if case .failed(_, _, let r) = outcome { return r.hadPendingTimeout }
            return false
        }()

        if engine.disk.hasUnresolvedTimedOutRequests() || outcomeHadPendingTimeout {
            var resolved = !engine.disk.hasUnresolvedTimedOutRequests()
            if !resolved {
                // Keep holding BOTH per-disk + gate locks until macOS completes the pending DA
                // request (ignoring ordinary SIGTERM; only explicit SIGINT aborts waiting).
                let forceExit = CancellationToken()
                let waitSigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
                let waitSigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
                waitSigInt.setEventHandler { forceExit.cancel() }
                waitSigTerm.setEventHandler {
                    if !json {
                        writeStderr("Received SIGTERM while macOS disk request is still pending; waiting for completion so lock ownership is preserved (send SIGINT to force exit)…")
                    }
                }
                waitSigInt.resume()
                waitSigTerm.resume()
                if !json {
                    writeStderr("Waiting for macOS to finish the pending disk request so exclusive lock ownership is preserved (press Ctrl+C / SIGINT to abort waiting)…")
                }
                resolved = engine.disk.waitForUnresolvedTimedOutRequests(timeout: nil, isCancelled: { forceExit.isCancelled })
                waitSigInt.cancel()
                waitSigTerm.cancel()
            }
            if !resolved {
                writeStderr("Warning: exited before macOS completed the pending disk request; lock released — do not unplug until Disk Utility confirms the disk is ejected.")
            } else {
                // Always reconcile a pending-timeout outcome once teardown is confirmed — even if
                // teardown already finished before we entered the wait loop!
                finalOutcome = engine.reconcilePendingTimeoutOutcome(outcome, originalDrive: drive)
            }
        }
        exit(reportOutcome(finalOutcome, json: json, ejectOnly: ejectOnly))
    }

case .success(.login(let action)):
    if geteuid() == 0 {
        writeStderr("Error: Cast Off refuses to run as root.")
        exit(ExitCode.refused.rawValue)
    }
    let service = SMAppService.mainApp
    do {
        switch action {
        case .on:
            try service.register()
        case .off:
            try service.unregister()
        case .status:
            break
        }
    } catch {
        writeStderr("Error: \(error.localizedDescription)")
        exit(ExitCode.failed.rawValue)
    }
    switch service.status {
    case .enabled:
        print("enabled")
    case .requiresApproval:
        print("requires approval")
    case .notRegistered:
        print("not registered")
    default:
        print("not found")
    }
    exit(ExitCode.success.rawValue)
}

