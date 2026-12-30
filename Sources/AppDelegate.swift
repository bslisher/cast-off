import AppKit
import ServiceManagement
import UserNotifications

final class CancellationToken {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private enum DriveOperationState {
    case working(status: String, token: CancellationToken, inFlightEject: Bool)
    case waiting(status: String, token: CancellationToken)
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    private let engine = EjectEngine()
    private var monitor: DiskMonitor!

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()

    private var driveStates: [String: DriveOperationState] = [:]
    private var recovery = RecoveryTracker()
    private var recoveryRecheckTimer: Timer?
    private var isReconcilingRecovery = false
    private var needsAnotherRecoveryReconcile = false
    private var lastDriveNotes: [String: String] = [:]
    private var activity: [String] = []
    private var activeFlash: (symbol: String, text: String)?
    private var pendingReset: DispatchWorkItem?
    private var notificationsAuthorized = false
    private var sigtermSource: DispatchSourceSignal?
    private var pendingTermination = false
    private var activeTerminationIsSystemPowerOff = false

    private var recoveryStoreURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent(AppInfo.bundleIdentifier, isDirectory: true)
            .appendingPathComponent("pending_recovery.json")
    }

    private lazy var timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        if geteuid() == 0 {
            showAlert(
                title: "Cast Off cannot run as root",
                message: "For safety, Cast Off must run as your normal user account so it cannot signal system daemons."
            )
            NSApp.terminate(nil)
            return
        }

        UNUserNotificationCenter.current().delegate = self
        requestNotificationsIfNeeded()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.setAccessibilityLabel("Cast Off — External Drive Ejector")

        loadPersistedRecoveryEntries()

        if let liveDisk = engine.disk as? LiveDiskBackend {
            liveDisk.onPendingTimeoutResolved = { [weak self] in
                DispatchQueue.main.async {
                    self?.prunePendingRetries()
                    self?.monitor?.triggerRefresh()
                    self?.refreshStatus()
                }
            }
        }

        monitor = DiskMonitor(backend: engine.disk) { [weak self] _ in
            self?.prunePendingRetries()
            self?.refreshStatus()
        }
        monitor.start()

        // Handle SIGTERM cleanly via AppKit's termination lifecycle so upgrades exit with status 0.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        term.setEventHandler {
            NSApp.terminate(nil)
        }
        term.resume()
        sigtermSource = term

        refreshStatus()
    }

    /// Attachment-bound, generation-tracked, coalesced reconciliation of verified retries,
    /// pending timeouts, and unverified startup candidates via `RecoveryTracker`.
    private func prunePendingRetries() {
        if isReconcilingRecovery {
            needsAnotherRecoveryReconcile = true
            return
        }
        let snapshot = recovery.makeSnapshot()
        guard !snapshot.isEmpty else {
            updateRecoveryRecheckTimer()
            return
        }
        isReconcilingRecovery = true
        needsAnotherRecoveryReconcile = false

        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let plan = RecoveryTracker.computePlan(snapshot: snapshot, disk: self.engine.disk)
            DispatchQueue.main.async {
                self.isReconcilingRecovery = false
                if !plan.isEmpty {
                    let result = self.recovery.apply(plan)
                    for ann in result.announcements {
                        self.record(ann.recordMessage)
                        if let title = ann.notificationTitle, let body = ann.notificationBody {
                            self.notify(title: title, body: body)
                        }
                    }
                    if result.changed {
                        self.persistRecoveryEntries()
                        self.refreshStatus()
                    }
                }
                self.updateRecoveryRecheckTimer()
                if self.needsAnotherRecoveryReconcile {
                    self.needsAnotherRecoveryReconcile = false
                    self.prunePendingRetries()
                }
            }
        }
    }

    private func updateRecoveryRecheckTimer() {
        if recovery.needsPeriodicRecheck {
            if recoveryRecheckTimer == nil {
                recoveryRecheckTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [weak self] _ in
                    self?.prunePendingRetries()
                }
            }
        } else {
            recoveryRecheckTimer?.invalidate()
            recoveryRecheckTimer = nil
        }
    }

    private func loadPersistedRecoveryEntries() {
        guard let data = try? Data(contentsOf: recoveryStoreURL) else { return }
        let decoded = RecoveryStoreCodec.decodeDrives(from: data)
        // Load synchronously into `unverifiedCandidates` BEFORE any later persist call can run,
        // so inconclusive startup probes are never erased and entries are never offered until verified!
        recovery.loadInitialCandidates(decoded)
        updateRecoveryRecheckTimer()
        prunePendingRetries()
    }

    private func persistRecoveryEntries() {
        // Persists verified retries, pending timeouts, AND unverified startup candidates together
        // so an inconclusive startup probe is never lost across unrelated writes or quits.
        let list = recovery.allPersistedDrives
        let url = recoveryStoreURL
        if list.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = RecoveryStoreCodec.encodeDrives(list) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Inspect the actual current Apple Event's `kAEQuitReason` ('why?') parameter descriptor
        // so ONLY genuine macOS logout/restart/shutdown events bypass the active-operation Quit guard.
        let isSystemPowerOff = QuitGuardPolicy.isSystemLogoutOrShutdown(
            event: NSAppleEventManager.shared().currentAppleEvent
        )
        activeTerminationIsSystemPowerOff = isSystemPowerOff
        if isSystemPowerOff {
            persistRecoveryEntries()
            return .terminateNow
        }
        let hasActiveWorkingOperation = driveStates.values.contains {
            if case .working = $0 { return true }
            return false
        }
        if hasActiveWorkingOperation || engine.disk.hasUnresolvedTimedOutRequests() {
            record("Quit deferred: macOS is still finishing an eject request")
            notify(
                title: "Cast Off is still ejecting a drive",
                body: "Wait for macOS to finish the active disk request before quitting."
            )
            return .terminateCancel
        }
        let hasWaitingWorkers = !driveStates.isEmpty
        if hasWaitingWorkers {
            pendingTermination = true
            for state in driveStates.values {
                if case .waiting(_, let token) = state {
                    token.cancel()
                }
            }
            return .terminateLater
        }
        persistRecoveryEntries()
        return .terminateNow
    }

    private func completeDeferredTerminationIfReady() {
        if pendingTermination && driveStates.isEmpty {
            pendingTermination = false
            let canQuit = activeTerminationIsSystemPowerOff || !engine.disk.hasUnresolvedTimedOutRequests()
            activeTerminationIsSystemPowerOff = false
            persistRecoveryEntries()
            if !canQuit {
                record("Quit deferred: a timed-out macOS disk request is still pending")
                notify(
                    title: "Cast Off cannot quit yet",
                    body: "A macOS disk request is still pending; Cast Off will stay open to track it."
                )
            }
            NSApp.reply(toApplicationShouldTerminate: canQuit)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        recoveryRecheckTimer?.invalidate()
        recoveryRecheckTimer = nil
        monitor?.stop()
        for state in driveStates.values {
            switch state {
            case .working(_, let token, _), .waiting(_, let token):
                token.cancel()
            }
        }
    }

    // MARK: - Menu (never blocks the main thread)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let drives = monitor.currentDrives
        monitor.triggerRefresh()
        prunePendingRetries()

        let mountedIDs = Set(drives.map(\.id))
        let pendingRetries = recovery.unmountedPendingEject.values
            .filter { !mountedIDs.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        if drives.isEmpty && pendingRetries.isEmpty {
            let emptyItem = NSMenuItem(title: "No External Drives Connected", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            emptyItem.image = NSImage(systemSymbolName: "externaldrive", accessibilityDescription: "No external drives")
            menu.addItem(emptyItem)
        } else {
            for drive in drives {
                menu.addItem(item(for: drive))
                if driveStates[drive.id] == nil {
                    menu.addItem(optionsSubmenuItem(for: drive))
                }
                if let note = lastDriveNotes[drive.id] {
                    addDisabled("   \(note)", to: menu)
                }
            }
            for retryDrive in pendingRetries {
                let retryItem = NSMenuItem(
                    title: "Retry Physical Eject: \(retryDrive.name) (\(retryDrive.id))",
                    action: driveStates[retryDrive.id] == nil ? #selector(retryPhysicalEjectClicked(_:)) : nil,
                    keyEquivalent: ""
                )
                retryItem.target = self
                retryItem.representedObject = retryDrive
                retryItem.isEnabled = driveStates[retryDrive.id] == nil
                retryItem.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Retry physical eject for \(retryDrive.name)")
                retryItem.toolTip = "Volumes were unmounted, but physical eject failed. Click to retry eject-only (refuses if volumes remounted)."
                if #available(macOS 14.4, *) {
                    retryItem.subtitle = "Unmounted — not safe to unplug yet"
                }
                menu.addItem(retryItem)
                if #unavailable(macOS 14.4) {
                    addDisabled("   Unmounted, but not safe to unplug yet", to: menu)
                }
            }
            if drives.count > 1 {
                menu.addItem(NSMenuItem.separator())
                let ejectAll = NSMenuItem(title: "Eject All External Drives", action: #selector(ejectAllClicked), keyEquivalent: "e")
                ejectAll.target = self
                ejectAll.isEnabled = drives.contains { driveStates[$0.id] == nil }
                ejectAll.image = NSImage(systemSymbolName: "eject.circle.fill", accessibilityDescription: "Eject all external drives")
                menu.addItem(ejectAll)
            }
        }

        menu.addItem(NSMenuItem.separator())

        if !activity.isEmpty {
            let recent = NSMenuItem(title: "Recent Activity", action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            activity.forEach { addDisabled($0, to: submenu) }
            submenu.addItem(NSMenuItem.separator())
            let copyLog = NSMenuItem(title: "Copy Activity Log", action: #selector(copyActivityClicked), keyEquivalent: "")
            copyLog.target = self
            submenu.addItem(copyLog)
            let clearLog = NSMenuItem(title: "Clear Recent Activity", action: #selector(clearActivityClicked), keyEquivalent: "")
            clearLog.target = self
            submenu.addItem(clearLog)
            recent.submenu = submenu
            menu.addItem(recent)
        }

        let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        switch SMAppService.mainApp.status {
        case .enabled:
            login.state = .on
        case .requiresApproval:
            login.state = .mixed
            login.toolTip = "Needs approval in System Settings > Login Items."
        default:
            login.state = .off
        }
        menu.addItem(login)

        let about = NSMenuItem(title: "About Cast Off…", action: #selector(showAboutClicked), keyEquivalent: "")
        about.target = self
        menu.addItem(about)

        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Cast Off", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func addDisabled(_ title: String, to menu: NSMenu) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private func optionsSubmenuItem(for drive: Drive) -> NSMenuItem {
        let more = NSMenuItem(title: "   Options for \(drive.name)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false

        let inspectItem = NSMenuItem(title: "Inspect What's Using It…", action: #selector(inspectClicked(_:)), keyEquivalent: "")
        inspectItem.target = self
        inspectItem.representedObject = drive
        inspectItem.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        sub.addItem(inspectItem)

        let waitItem = NSMenuItem(title: "Eject When Free (Passive Wait)", action: #selector(waitClicked(_:)), keyEquivalent: "")
        waitItem.target = self
        waitItem.representedObject = drive
        waitItem.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
        sub.addItem(waitItem)

        if !drive.volumes.isEmpty {
            sub.addItem(NSMenuItem.separator())

            let openItem = NSMenuItem(
                title: drive.volumes.count > 1 ? "Open Volumes in Finder" : "Open in Finder",
                action: #selector(openInFinderClicked(_:)),
                keyEquivalent: ""
            )
            openItem.target = self
            openItem.representedObject = drive
            openItem.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            sub.addItem(openItem)

            let copyPathItem = NSMenuItem(
                title: drive.volumes.count > 1 ? "Copy Mount Paths" : "Copy Mount Path",
                action: #selector(copyMountPathClicked(_:)),
                keyEquivalent: ""
            )
            copyPathItem.target = self
            copyPathItem.representedObject = drive
            copyPathItem.image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: nil)
            sub.addItem(copyPathItem)
        }

        sub.addItem(NSMenuItem.separator())
        let diskUtilItem = NSMenuItem(title: "Open Disk Utility…", action: #selector(openDiskUtilityClicked), keyEquivalent: "")
        diskUtilItem.target = self
        diskUtilItem.image = NSImage(systemSymbolName: "internaldrive", accessibilityDescription: nil)
        sub.addItem(diskUtilItem)

        more.submenu = sub
        return more
    }

    private func item(for drive: Drive) -> NSMenuItem {
        let item: NSMenuItem
        if let state = driveStates[drive.id] {
            switch state {
            case .working(let status, _, let inFlight):
                item = NSMenuItem(title: "\(drive.name): \(status)", action: inFlight ? nil : #selector(cancelClicked(_:)), keyEquivalent: "")
                item.target = self
                item.isEnabled = !inFlight
                item.toolTip = inFlight
                    ? "macOS is completing the unmount/eject request and cannot be cancelled."
                    : "Click to cancel before macOS begins unmounting."
            case .waiting(let status, _):
                item = NSMenuItem(title: "Stop Waiting — \(drive.name) (\(status))", action: #selector(cancelClicked(_:)), keyEquivalent: "")
                item.target = self
            }
        } else {
            // Direct 1-click eject item (no submenu attached so AppKit fires the action immediately).
            let prefix: String
            if drive.mediaKind == .diskImage {
                prefix = "Detach "
            } else if drive.volumes.count > 1 {
                prefix = "Eject Disk: "
            } else {
                prefix = "Eject "
            }
            item = NSMenuItem(title: prefix + drive.name, action: #selector(ejectClicked(_:)), keyEquivalent: "")
            item.target = self
            if #available(macOS 14.4, *), let subtitle = drive.menuSubtitle {
                item.subtitle = subtitle
            }
            var tipParts: [String] = []
            if let subtitle = drive.menuSubtitle {
                tipParts.append(subtitle)
            }
            if drive.isMultiStore {
                tipParts.append("Part of a multi-disk APFS/RAID container; Cast Off will not auto-eject.")
            } else if drive.volumes.count > 1 {
                tipParts.append("These volumes share physical disk \(drive.id), so they eject together.")
            } else {
                tipParts.append("Click to eject physical disk \(drive.id).")
            }
            item.toolTip = tipParts.joined(separator: " — ")
        }

        item.representedObject = drive
        let kindLabel = drive.mediaKind == .diskImage ? "Disk image" : "External drive"
        item.image = NSImage(systemSymbolName: drive.menuSymbolName, accessibilityDescription: "\(kindLabel) \(drive.name)")
        return item
    }

    // MARK: - Actions

    @objc private func ejectClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        startEject(drive)
    }

    @objc private func retryPhysicalEjectClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        startPhysicalEjectOnly(drive)
    }

    @objc private func ejectAllClicked() {
        for drive in monitor.currentDrives where driveStates[drive.id] == nil {
            startEject(drive)
        }
    }

    @objc private func inspectClicked(_ sender: NSMenuItem) {
        guard !pendingTermination, let drive = sender.representedObject as? Drive else { return }
        guard driveStates[drive.id] == nil else { return }

        let token = CancellationToken()
        driveStates[drive.id] = .working(status: "Inspecting…", token: token, inFlightEject: false)
        refreshStatus()

        DispatchQueue.global(qos: .userInitiated).async {
            let inspection = self.engine.inspect(drive, isCancelled: { token.isCancelled })
            let remediation = self.engine.buildRemediation(from: inspection)
            DispatchQueue.main.async {
                self.driveStates[drive.id] = nil
                self.refreshStatus()
                if self.pendingTermination {
                    self.completeDeferredTerminationIfReady()
                    return
                }
                if token.isCancelled { return }
                self.presentInspectionOrRemediation(
                    drive: drive,
                    title: "What's using \(drive.name)",
                    leadMessage: inspection.holders.isEmpty && inspection.nestedDiskImages.isEmpty
                        && !inspection.timeMachine.canSafelyOfferStop
                        ? "No user-visible apps or processes currently have files open on \(drive.name)."
                        : "The following items are currently using \(drive.name):",
                    inspection: inspection,
                    remediation: remediation,
                    stopAttempts: [],
                    notes: [],
                    isBusyResult: false
                )
            }
        }
    }

    @objc private func waitClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        startWatching(drive)
    }

    @objc private func openInFinderClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        for vol in drive.volumes {
            NSWorkspace.shared.open(URL(fileURLWithPath: vol.path))
        }
    }

    @objc private func copyMountPathClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        let paths = drive.volumes.map(\.path).joined(separator: "\n")
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths, forType: .string)
        record("\(drive.name): copied mount path to clipboard")
    }

    @objc private func openDiskUtilityClicked() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app"))
    }

    @objc private func copyActivityClicked() {
        guard !activity.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(activity.joined(separator: "\n"), forType: .string)
    }

    @objc private func clearActivityClicked() {
        activity.removeAll()
    }

    @objc private func showAboutClicked() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Cast Off"
        let buildSuffix = AppInfo.buildNumber.map { " (\($0))" } ?? ""
        alert.informativeText = """
        Version \(AppInfo.version)\(buildSuffix)

        Safely unties and ejects external Mac drives without ever force-ejecting or sending SIGKILL.

        • In-process Disk Arbitration unmount & physical eject
        • Verified Apple-signed read-only indexer auto-stop
        • Graceful cooperative Quit for open apps & nested images
        • MIT License
        """
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Website…")
        alert.addButton(withTitle: "GitHub…")
        let response = alert.runModal()
        if response == .alertSecondButtonReturn {
            NSWorkspace.shared.open(AppInfo.websiteURL)
        } else if response == .alertThirdButtonReturn {
            NSWorkspace.shared.open(AppInfo.repositoryURL)
        }
    }

    @objc private func cancelClicked(_ sender: NSMenuItem) {
        guard let drive = sender.representedObject as? Drive else { return }
        guard let state = driveStates[drive.id] else { return }
        switch state {
        case .working(_, let token, let inFlight):
            if !inFlight {
                token.cancel()
                driveStates[drive.id] = .working(status: "Cancelling…", token: token, inFlightEject: false)
            }
        case .waiting(_, let token):
            token.cancel()
            driveStates[drive.id] = .waiting(status: "Stopping…", token: token)
        }
        refreshStatus()
    }

    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            showAlert(title: "Couldn't change Start at Login", message: error.localizedDescription)
        }
    }

    // MARK: - Execution Helpers

    private func startEject(_ drive: Drive) {
        guard !pendingTermination, driveStates[drive.id] == nil else { return }
        let token = CancellationToken()
        lastDriveNotes[drive.id] = nil
        driveStates[drive.id] = .working(status: "Ejecting…", token: token, inFlightEject: false)
        refreshStatus()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.engine.performEject(
                drive,
                options: EjectOptions(),
                isCancelled: { token.isCancelled },
                onProgress: { progress in
                    DispatchQueue.main.async {
                        self.updateProgress(driveID: drive.id, token: token, progress: progress, isWait: false)
                    }
                }
            )
            DispatchQueue.main.async {
                self.driveStates[drive.id] = nil
                self.monitor.triggerRefresh()
                if self.pendingTermination {
                    let willTerminate = self.activeTerminationIsSystemPowerOff || !self.engine.disk.hasUnresolvedTimedOutRequests()
                    self.recordRecoveryState(for: drive, outcome: outcome)
                    self.completeDeferredTerminationIfReady()
                    if !willTerminate {
                        self.finish(drive, outcome, afterWaiting: false)
                    }
                    return
                }
                self.finish(drive, outcome, afterWaiting: false)
            }
        }
    }

    private func startPhysicalEjectOnly(_ drive: Drive) {
        guard !pendingTermination, driveStates[drive.id] == nil else { return }
        let token = CancellationToken()
        lastDriveNotes[drive.id] = nil
        driveStates[drive.id] = .working(status: "Retrying physical eject…", token: token, inFlightEject: false)
        refreshStatus()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.engine.performPhysicalEjectOnly(
                drive,
                isCancelled: { token.isCancelled },
                onProgress: { progress in
                    DispatchQueue.main.async {
                        self.updateProgress(driveID: drive.id, token: token, progress: progress, isWait: false)
                    }
                }
            )
            DispatchQueue.main.async {
                self.driveStates[drive.id] = nil
                self.monitor.triggerRefresh()
                if self.pendingTermination {
                    let willTerminate = self.activeTerminationIsSystemPowerOff || !self.engine.disk.hasUnresolvedTimedOutRequests()
                    self.recordRecoveryState(for: drive, outcome: outcome)
                    self.completeDeferredTerminationIfReady()
                    if !willTerminate {
                        self.finish(drive, outcome, afterWaiting: false)
                    }
                    return
                }
                self.finish(drive, outcome, afterWaiting: false)
            }
        }
    }

    private func startRemediation(_ drive: Drive, actions: [ApprovedAction]) {
        guard !pendingTermination, driveStates[drive.id] == nil else { return }
        let token = CancellationToken()
        lastDriveNotes[drive.id] = nil
        driveStates[drive.id] = .working(status: "Closing jobs…", token: token, inFlightEject: false)
        refreshStatus()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = self.engine.remediateAndEject(
                drive,
                actions: actions,
                isCancelled: { token.isCancelled },
                onProgress: { progress in
                    DispatchQueue.main.async {
                        self.updateProgress(driveID: drive.id, token: token, progress: progress, isWait: false)
                    }
                }
            )
            DispatchQueue.main.async {
                self.driveStates[drive.id] = nil
                self.monitor.triggerRefresh()
                if self.pendingTermination {
                    let willTerminate = self.activeTerminationIsSystemPowerOff || !self.engine.disk.hasUnresolvedTimedOutRequests()
                    self.recordRecoveryState(for: drive, outcome: outcome)
                    self.completeDeferredTerminationIfReady()
                    if !willTerminate {
                        self.finish(drive, outcome, afterWaiting: false)
                    }
                    return
                }
                self.finish(drive, outcome, afterWaiting: false)
            }
        }
    }

    private func startWatching(_ drive: Drive) {
        guard !pendingTermination, driveStates[drive.id] == nil else { return }
        requestNotificationsIfNeeded()

        let token = CancellationToken()
        lastDriveNotes[drive.id] = nil
        driveStates[drive.id] = .waiting(status: "Waiting…", token: token)
        record("\(drive.name): waiting passively until free")
        refreshStatus()

        DispatchQueue.global(qos: .utility).async {
            let outcome = self.engine.waitAndEject(
                drive,
                timeout: nil,
                isCancelled: { token.isCancelled },
                onProgress: { progress in
                    DispatchQueue.main.async {
                        self.updateProgress(driveID: drive.id, token: token, progress: progress, isWait: true)
                    }
                }
            )
            DispatchQueue.main.async {
                self.driveStates[drive.id] = nil
                self.monitor.triggerRefresh()
                if self.pendingTermination {
                    let willTerminate = self.activeTerminationIsSystemPowerOff || !self.engine.disk.hasUnresolvedTimedOutRequests()
                    self.recordRecoveryState(for: drive, outcome: outcome)
                    if willTerminate {
                        if case .unmountedButEjectFailed = outcome {
                            self.notify(
                                title: "\(drive.name) is not safe to unplug yet",
                                body: "Volumes unmounted, but physical eject failed while Cast Off was quitting."
                            )
                        }
                        self.completeDeferredTerminationIfReady()
                        return
                    }
                    self.completeDeferredTerminationIfReady()
                    self.finish(drive, outcome, afterWaiting: true)
                    return
                }
                self.finish(drive, outcome, afterWaiting: true)
            }
        }
    }

    private func recordRecoveryState(for drive: Drive, outcome: EjectOutcome) {
        switch outcome {
        case .unmountedButEjectFailed(_, _, let report):
            let recoveryTarget = report.pendingRecoveryDrive ?? report.drive
            if recoveryTarget.identity.appearanceTime != nil {
                recovery.recordUnmountedPendingEject(recoveryTarget)
                persistRecoveryEntries()
            }
            lastDriveNotes[drive.id] = "Unmounted, but physical eject failed — do not unplug yet"
            record("\(recoveryTarget.name): volumes unmounted, but physical eject failed")
        case .failed(_, _, let report) where report.hadPendingTimeout:
            let recoveryTarget = report.pendingRecoveryDrive ?? report.drive
            recovery.recordPendingTimeout(recoveryTarget)
            persistRecoveryEntries()
            updateRecoveryRecheckTimer()
            lastDriveNotes[drive.id] = "Timed out waiting for macOS — do not unplug yet"
            record("\(recoveryTarget.name): macOS disk request timed out")
        case .ejected, .disconnected, .replaced:
            recovery.clear(driveID: drive.id)
            persistRecoveryEntries()
            updateRecoveryRecheckTimer()
        default:
            break
        }
    }

    private func updateProgress(driveID: String, token: CancellationToken, progress: EjectProgress, isWait: Bool) {
        guard driveStates[driveID] != nil else { return }
        switch progress {
        case .checkingDrive:
            driveStates[driveID] = isWait ? .waiting(status: "Checking…", token: token) : .working(status: "Checking…", token: token, inFlightEject: false)
        case .ejecting:
            driveStates[driveID] = .working(status: "Preparing unmount…", token: token, inFlightEject: false)
        case .inFlightEject:
            driveStates[driveID] = .working(status: "Unmounting / ejecting (in flight)…", token: token, inFlightEject: true)
        case .scanningHolders:
            driveStates[driveID] = .working(status: "Checking what's using it…", token: token, inFlightEject: false)
        case .stopping(let target):
            driveStates[driveID] = .working(status: "Nicely stopping \(target)…", token: token, inFlightEject: false)
        case .waiting(let summary):
            driveStates[driveID] = .waiting(status: summary, token: token)
        }
        refreshStatus()
    }

    // MARK: - Results

    private func finish(_ drive: Drive, _ outcome: EjectOutcome, afterWaiting: Bool) {
        switch outcome {
        case .ejected(let report):
            recovery.clear(driveID: drive.id)
            persistRecoveryEntries()
            updateRecoveryRecheckTimer()
            lastDriveNotes[drive.id] = nil
            var details: [String] = []
            if !report.exitedNames.isEmpty {
                details.append("Exited: \(report.exitedNames.joined(separator: ", "))")
            }
            if !report.releasedNames.isEmpty {
                details.append("Released drive: \(report.releasedNames.joined(separator: ", "))")
            }
            if !report.nestedImagesEjected.isEmpty {
                let names = report.nestedImagesEjected.map { URL(fileURLWithPath: $0).lastPathComponent }
                details.append("Ejected nested images: \(names.joined(separator: ", "))")
            }
            if report.timeMachineStopped {
                details.append("Stopped Time Machine backup")
            }
            if report.finderWindowsClosed {
                details.append("Closed Finder windows")
            }
            let summary = details.isEmpty ? "" : " " + details.joined(separator: ". ") + "."

            // Reserve "Safe to unplug" strictly for verified physical media (`mediaKind == .physical`)!
            // Disk images report "Disk image detached" (with outer-drive reminder when nested);
            // unknown media types report neutral "Ejected".
            switch report.drive.mediaKind {
            case .physical:
                record("\(drive.name): ejected.\(summary)")
                if driveStates.isEmpty {
                    flash(symbol: "checkmark.circle.fill", text: "Safe to unplug: \(drive.name)")
                } else {
                    refreshStatus()
                }
                if afterWaiting {
                    notify(title: "\(drive.name) is safe to unplug", body: summary.trimmingCharacters(in: .whitespaces))
                }

            case .diskImage:
                if let parent = report.drive.nestedParentDriveName {
                    record("\(drive.name): disk image detached (eject \(parent) separately before unplugging).\(summary)")
                    if driveStates.isEmpty {
                        flash(symbol: "checkmark.circle.fill", text: "Image detached — eject \(parent)")
                    } else {
                        refreshStatus()
                    }
                    notify(
                        title: "Disk image \(drive.name) detached",
                        body: "Eject \(parent) separately before unplugging.\(summary)"
                    )
                } else {
                    record("\(drive.name): disk image detached.\(summary)")
                    if driveStates.isEmpty {
                        flash(symbol: "checkmark.circle.fill", text: "Disk image detached: \(drive.name)")
                    } else {
                        refreshStatus()
                    }
                    if afterWaiting {
                        notify(title: "Disk image \(drive.name) detached", body: summary.trimmingCharacters(in: .whitespaces))
                    }
                }

            case .unknown:
                record("\(drive.name): ejected.\(summary)")
                if driveStates.isEmpty {
                    flash(symbol: "checkmark.circle.fill", text: "Ejected: \(drive.name)")
                } else {
                    refreshStatus()
                }
                if afterWaiting {
                    notify(title: "\(drive.name) ejected", body: summary.trimmingCharacters(in: .whitespaces))
                }
            }

        case .dryRunClear, .dryRunUncertain:
            refreshStatus()

        case .disconnected:
            recovery.clear(driveID: drive.id)
            persistRecoveryEntries()
            updateRecoveryRecheckTimer()
            lastDriveNotes[drive.id] = nil
            record("\(drive.name): disconnected before eject completed")
            refreshStatus()
            if afterWaiting {
                notify(title: "\(drive.name) was disconnected", body: "The drive disappeared before Cast Off could eject it.")
            }

        case .replaced:
            recovery.clear(driveID: drive.id)
            persistRecoveryEntries()
            updateRecoveryRecheckTimer()
            lastDriveNotes[drive.id] = "Drive was replaced; action cancelled"
            record("\(drive.name): stopped because a different drive was connected at \(drive.id)")
            refreshStatus()
            showAlert(
                title: "\(drive.name) was replaced",
                message: "Another disk took over \(drive.id). Cast Off aborted without touching the new drive."
            )

        case .cancelled:
            record("\(drive.name): cancelled")
            refreshStatus()

        case .unmountedButEjectFailed(_, let details, let report):
            let recoveryTarget = report.pendingRecoveryDrive ?? report.drive
            let canOfferRetry = recoveryTarget.identity.appearanceTime != nil
            if canOfferRetry {
                recovery.recordUnmountedPendingEject(recoveryTarget)
                persistRecoveryEntries()
                updateRecoveryRecheckTimer()
            }
            lastDriveNotes[drive.id] = "Unmounted, but physical eject failed — do not unplug yet"
            record("\(recoveryTarget.name): volumes unmounted, but physical eject failed")
            refreshStatus()
            let guidance = canOfferRetry
                ? "You can retry physical eject from the Cast Off menu."
                : "Verify and eject the physical disk in Disk Utility before unplugging."
            showAlert(
                title: "\(recoveryTarget.name) is not safe to unplug yet",
                message: "Volumes were unmounted, but macOS could not finish ejecting the physical disk. \(guidance)\n\n\(details)"
            )

        case .blocked(_, let details, let report):
            let holderNames = report.inspection?.holders.map(\.displayName) ?? []
            let brief = holderNames.isEmpty ? "Busy" : "In use by \(holderNames.prefix(3).joined(separator: ", "))"
            lastDriveNotes[drive.id] = brief
            record("\(drive.name): \(brief)")
            refreshStatus()

            if report.osReportedBusy, let inspection = report.inspection, let remediation = report.availableRemediation {
                presentInspectionOrRemediation(
                    drive: drive,
                    title: "\(drive.name) is still in use",
                    leadMessage: details,
                    inspection: inspection,
                    remediation: remediation,
                    stopAttempts: report.stopAttempts,
                    notes: report.notes,
                    isBusyResult: true
                )
            } else {
                offerPassiveWaitOnly(drive: drive, title: "\(drive.name) is still in use", message: details)
            }

        case .failed(let fc, let details, let report):
            if report.hadPendingTimeout {
                let recoveryTarget = report.pendingRecoveryDrive ?? report.drive
                recovery.recordPendingTimeout(recoveryTarget)
                persistRecoveryEntries()
                updateRecoveryRecheckTimer()
                prunePendingRetries()
            }
            lastDriveNotes[drive.id] = "Couldn't eject (\(fc.rawValue))"
            record("\(drive.name): couldn't eject")
            refreshStatus()
            showAlert(
                title: "Couldn't eject \(drive.name)",
                message: details.isEmpty ? "macOS did not provide a reason." : details
            )

        case .timedOut:
            lastDriveNotes[drive.id] = "Timed out waiting"
            record("\(drive.name): timed out waiting")
            refreshStatus()
        }
    }

    // MARK: - Interactive Cooperative Remediation Dialog

    private struct CheckboxChoice {
        let button: NSButton
        let action: ApprovedAction
    }

    private func presentInspectionOrRemediation(
        drive: Drive,
        title: String,
        leadMessage: String,
        inspection: DriveInspection,
        remediation: AvailableRemediation,
        stopAttempts: [StopAttemptResult],
        notes: [String],
        isBusyResult: Bool
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title

        var lines: [String] = []
        if !leadMessage.isEmpty {
            lines.append(leadMessage)
        }

        let stayedOpen = stopAttempts.filter { $0.status == .stayedOpen }
        if !stayedOpen.isEmpty {
            lines.append("Stayed open: " + stayedOpen.map { "\($0.displayName)\($0.detail.map { " (\($0))" } ?? "")" }.joined(separator: ", "))
        }
        let exited = stopAttempts.filter { $0.status == .exited }
        if !exited.isEmpty {
            lines.append("Exited: " + exited.map(\.displayName).joined(separator: ", "))
        }
        let released = stopAttempts.filter { $0.status == .releasedVolume || $0.status == .alreadyExited }
        if !released.isEmpty {
            lines.append("Released drive: " + released.map(\.displayName).joined(separator: ", "))
        }
        let skipped = stopAttempts.filter { $0.status == .skippedIdentityChanged || $0.status == .probeFailed }
        if !skipped.isEmpty {
            lines.append("Skipped / could not verify: " + skipped.map(\.displayName).joined(separator: ", "))
        }

        if inspection.scanCompleteness != .completeForCurrentUser {
            lines.append("Note: open-file scan was \(inspection.scanCompleteness.rawValue); some holders may not be visible.")
        } else if isBusyResult && inspection.holders.isEmpty && inspection.nestedDiskImages.isEmpty
            && !inspection.timeMachine.canSafelyOfferStop
        {
            lines.append("No user-owned processes were visible to lsof. A macOS system service (such as Spotlight indexing) or kernel handle may be holding the drive.")
        }

        for idx in remediation.autoStopIndexers {
            lines.append("• Apple indexing/thumbnail worker \(idx.displayName) (PID \(idx.pid)) — will be asked to quit automatically once other blockers clear.")
        }
        for shellNote in remediation.shellInstructions {
            lines.append("• \(shellNote)")
        }
        for reason in remediation.protectedReasons {
            lines.append("• \(reason)")
        }
        for note in notes {
            lines.append("• \(note)")
        }

        alert.informativeText = lines.joined(separator: "\n\n")

        // Build selectable cooperative action checkboxes.
        // Safe consent policy: SIGTERM-based actions and Time Machine stop default UNCHECKED;
        // non-signal cooperative actions (standard macOS Quit preserving Save prompts, nested
        // disk image eject, Finder windows) default checked.
        var choices: [CheckboxChoice] = []
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6

        func addCheckbox(title: String, checked: Bool, action: ApprovedAction) {
            let btn = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            btn.state = checked ? .on : .off
            btn.lineBreakMode = .byTruncatingMiddle
            btn.setAccessibilityLabel(title)
            stack.addArrangedSubview(btn)
            choices.append(CheckboxChoice(button: btn, action: action))
        }

        for img in remediation.nestedDiskImages {
            let name = URL(fileURLWithPath: img.imagePath).lastPathComponent
            addCheckbox(
                title: "Eject mounted disk image \"\(name)\" first",
                checked: true,
                action: .ejectNestedImages(images: [img])
            )
        }

        if remediation.stopTimeMachineBackup {
            addCheckbox(
                title: "Stop whichever Time Machine backup is currently active (global tmutil stopbackup)",
                checked: false,
                action: .stopTimeMachineBackup
            )
        }

        if remediation.closeFinderWindows {
            addCheckbox(
                title: "Close Finder windows open to \(drive.name)",
                checked: true,
                action: .closeFinderWindows
            )
        }

        for app in remediation.quitApps {
            guard let appInstance = app.owningAppInstanceID ?? app.instanceID else { continue }
            let appName = app.owningAppName ?? app.displayName
            let pathNote = app.samplePaths.first.map { " — \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? ""
            let target = ApprovedProcessTarget(
                instanceID: appInstance,
                displayName: appName,
                category: .guiApp,
                bundleIdentifier: app.bundleIdentifier
            )
            addCheckbox(
                title: "Quit \(appName) normally (prompts to save unsaved work)\(pathNote)",
                checked: true,
                action: .quitApps(targets: [target])
            )
        }

        var serviceButtons: [NSButton] = []
        let serviceMasterToggle: NSButton?
        let serviceGroupController: AlertCheckboxGroupController?

        if remediation.stopAnalysisServices.count >= 2 {
            let toggle = NSButton(
                checkboxWithTitle: "Select all \(remediation.stopAnalysisServices.count) Apple background services (consumer-first order)",
                target: nil,
                action: nil
            )
            toggle.state = .off
            toggle.font = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            toggle.setAccessibilityLabel(toggle.title)
            stack.addArrangedSubview(toggle)
            serviceMasterToggle = toggle
            serviceGroupController = AlertCheckboxGroupController(master: toggle)
        } else {
            serviceMasterToggle = nil
            serviceGroupController = nil
        }

        for svc in remediation.stopAnalysisServices {
            guard let inst = svc.instanceID else { continue }
            let target = ApprovedProcessTarget(
                instanceID: inst,
                displayName: svc.displayName,
                category: .appleAnalysisService,
                bundleIdentifier: nil
            )
            let writeTag = svc.hasOpenWrites ? " ⚠️ writing" : ""
            let photosNote = (svc.processName == "photolibraryd" || svc.processName == "cloudphotod")
                ? " (pauses Photos/iCloud sync)"
                : ""
            let title = "Ask \(svc.displayName) (PID \(svc.pid))\(writeTag) to quit (SIGTERM)\(photosNote)"
            let btn = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            btn.state = .off
            btn.lineBreakMode = .byTruncatingMiddle
            btn.setAccessibilityLabel(title)
            stack.addArrangedSubview(btn)
            choices.append(CheckboxChoice(button: btn, action: .stopAnalysisServices(targets: [target])))
            serviceButtons.append(btn)
        }

        if let groupController = serviceGroupController {
            groupController.bind(children: serviceButtons)
        }

        for cli in remediation.stopCLIProcesses {
            guard let inst = cli.instanceID else { continue }
            let writeTag = cli.hasOpenWrites ? " ⚠️ writing" : ""
            let pathNote = cli.samplePaths.first.map { " — \(URL(fileURLWithPath: $0).lastPathComponent)" } ?? ""
            let target = ApprovedProcessTarget(
                instanceID: inst,
                displayName: cli.displayName,
                category: .cliProcess,
                bundleIdentifier: nil
            )
            addCheckbox(
                title: "Ask \(cli.displayName) (PID \(cli.pid))\(writeTag) to quit (SIGTERM)\(pathNote)",
                checked: false,
                action: .stopCLIProcesses(targets: [target])
            )
        }

        if !choices.isEmpty {
            let totalRows = choices.count + (serviceMasterToggle != nil ? 1 : 0)
            let containerWidth: CGFloat = 460
            let contentHeight = CGFloat(totalRows) * 24 + 12
            stack.frame = NSRect(x: 0, y: 0, width: containerWidth - 20, height: contentHeight)

            if totalRows > 6 {
                let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: containerWidth, height: 170))
                scroll.hasVerticalScroller = true
                scroll.drawsBackground = false
                scroll.documentView = stack
                alert.accessoryView = scroll
            } else {
                alert.accessoryView = stack
            }

            let applyBtn = alert.addButton(withTitle: "Apply Selected & Eject")
            let waitBtn = alert.addButton(withTitle: "Eject When Free")
            if remediation.openSpotlightSettings {
                _ = alert.addButton(withTitle: "Spotlight Settings…")
            }
            let cancelBtn = alert.addButton(withTitle: "Not Now")
            cancelBtn.keyEquivalent = "\u{1b}"
            if !choices.contains(where: { $0.button.state == .on }) {
                applyBtn.keyEquivalent = ""
                waitBtn.keyEquivalent = "\r"
            }

            let response = withExtendedLifetime(serviceGroupController) {
                alert.runModal()
            }
            if response == .alertFirstButtonReturn {
                let selected = choices.filter { $0.button.state == .on }.map(\.action)
                // Even if user unchecked all boxes (e.g. after manually closing a window/shell),
                // re-run re-inspection + safe indexer auto-stop + bounded retry.
                startRemediation(drive, actions: selected)
            } else if response == .alertSecondButtonReturn {
                startWatching(drive)
            } else if remediation.openSpotlightSettings && response == .alertThirdButtonReturn {
                openSpotlightPrivacySettings()
            }
        } else {
            alert.addButton(withTitle: "Eject When Free")
            if remediation.openSpotlightSettings {
                alert.addButton(withTitle: "Spotlight Settings…")
            }
            let cancelBtn = alert.addButton(withTitle: "Not Now")
            cancelBtn.keyEquivalent = "\u{1b}"

            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                startWatching(drive)
            } else if remediation.openSpotlightSettings && response == .alertSecondButtonReturn {
                openSpotlightPrivacySettings()
            }
        }
    }

    private func offerPassiveWaitOnly(drive: Drive, title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message + "\n\nCast Off can keep checking passively and eject the drive as soon as it's free."
        alert.addButton(withTitle: "Eject When Free")
        alert.addButton(withTitle: "Not Now")
        if alert.runModal() == .alertFirstButtonReturn {
            startWatching(drive)
        }
    }

    private func openSpotlightPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Spotlight-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Status & Notifications

    private func record(_ message: String) {
        activity.insert("\(timeFormatter.string(from: Date()))  \(message)", at: 0)
        activity = Array(activity.prefix(15))
    }

    private func refreshStatus() {
        let workingCount = driveStates.values.filter {
            if case .working = $0 { return true }
            return false
        }.count
        let waitingCount = driveStates.values.filter {
            if case .waiting = $0 { return true }
            return false
        }.count

        if workingCount > 0 {
            pendingReset?.cancel()
            pendingReset = nil
            activeFlash = nil
            let label = workingCount == 1 ? "Ejecting…" : "Ejecting (\(workingCount))…"
            setStatus(symbol: "hourglass", text: label, accessibility: "Cast Off: \(label)")
        } else if waitingCount > 0 {
            pendingReset?.cancel()
            pendingReset = nil
            activeFlash = nil
            let label = waitingCount == 1 ? "Waiting…" : "Waiting (\(waitingCount))…"
            setStatus(symbol: "hourglass", text: label, accessibility: "Cast Off: \(label)")
        } else if let flash = activeFlash {
            // Preserve the named eject success flash across routine DiskMonitor refreshes.
            setStatus(symbol: flash.symbol, text: flash.text, accessibility: "Cast Off: \(flash.text)")
        } else {
            let count = monitor?.currentDrives.count ?? 0
            let pendingCount = recovery.unmountedPendingEject.count
            let detail: String
            if pendingCount > 0 {
                detail = pendingCount == 1
                    ? "Cast Off — 1 drive awaiting physical eject retry"
                    : "Cast Off — \(pendingCount) drives awaiting physical eject retry"
            } else if count == 0 {
                detail = "Cast Off — No external drives connected"
            } else if count == 1 {
                detail = "Cast Off — 1 external drive connected"
            } else {
                detail = "Cast Off — \(count) external drives connected"
            }
            let symbol = pendingCount > 0 ? "exclamationmark.triangle.fill" : "eject.fill"
            setStatus(symbol: symbol, text: "", accessibility: detail)
        }
    }

    private func flash(symbol: String, text: String) {
        pendingReset?.cancel()
        activeFlash = (symbol, text)
        setStatus(symbol: symbol, text: text, accessibility: "Cast Off: \(text)")
        let reset = DispatchWorkItem { [weak self] in
            self?.activeFlash = nil
            self?.refreshStatus()
        }
        pendingReset = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: reset)
    }

    private func setStatus(symbol: String, text: String, accessibility: String) {
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.title = text.isEmpty ? "" : " \(text)"
        statusItem.button?.toolTip = accessibility
        statusItem.button?.setAccessibilityLabel(accessibility)
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    private func requestNotificationsIfNeeded() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.notificationsAuthorized = granted
            }
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { [weak self] error in
            if error != nil || self?.notificationsAuthorized == false {
                // Notification unavailable (e.g. denied or ad-hoc unsigned); menu bar flash/activity already recorded.
            }
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// Synchronizes a "Select all background services" master checkbox with individual service checkboxes
/// inside the modal remediation alert. Kept alive via `withExtendedLifetime` for the modal duration.
private final class AlertCheckboxGroupController: NSObject {
    private weak var master: NSButton?
    private var children: [NSButton] = []

    init(master: NSButton) {
        self.master = master
        super.init()
        master.target = self
        master.action = #selector(masterToggled(_:))
    }

    func bind(children: [NSButton]) {
        self.children = children
        for child in children {
            child.target = self
            child.action = #selector(childToggled(_:))
        }
    }

    @objc private func masterToggled(_ sender: NSButton) {
        let targetState: NSControl.StateValue = (sender.state == .on) ? .on : .off
        for child in children {
            child.state = targetState
        }
    }

    @objc private func childToggled(_ sender: NSButton) {
        guard let master = master else { return }
        let onCount = children.filter { $0.state == .on }.count
        if onCount == 0 {
            master.state = .off
        } else if onCount == children.count {
            master.state = .on
        } else {
            master.state = .mixed
        }
    }
}

