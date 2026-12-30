import Foundation

// MARK: - Raw Parsed Records

struct RawLsofProcess: Equatable {
    let pid: pid_t
    let command: String
    let uid: uid_t?
    var handles: [OpenFileHandle]
}

// MARK: - lsof -F pcufatn0 Parser

/// Parses NUL-delimited `lsof -F pcufatn0` output.
/// Each process record begins with `p<pid>\0...` and is followed by one or more
/// file-descriptor lines beginning with `f<fd>\0...`.
func parseLsofRecords(_ data: Data) -> [RawLsofProcess] {
    var processes: [pid_t: RawLsofProcess] = [:]
    var order: [pid_t] = []

    var currentPID: pid_t?
    var currentFD: String?
    var currentAccess: AccessMode = .none
    var currentFileType: String = ""
    var currentPath: String = ""

    func flushHandle() {
        guard let pid = currentPID, let fd = currentFD else { return }
        let handle = OpenFileHandle(
            fdType: fd,
            fileType: currentFileType,
            accessMode: currentAccess,
            path: currentPath
        )
        if var proc = processes[pid] {
            if !proc.handles.contains(handle) {
                proc.handles.append(handle)
                processes[pid] = proc
            }
        }
        currentFD = nil
        currentAccess = .none
        currentFileType = ""
        currentPath = ""
    }

    // Split by newline (0x0A) into lines; each line consists of NUL-delimited (0x00) fields.
    let lines = data.split(separator: 0x0A, omittingEmptySubsequences: true)
    for line in lines {
        let fields = line.split(separator: 0x00, omittingEmptySubsequences: true)
        guard let firstField = fields.first, let firstByte = firstField.first else { continue }

        if firstByte == UInt8(ascii: "p") {
            flushHandle()
            var pid: pid_t?
            var command = ""
            var uid: uid_t?

            for field in fields {
                guard let tag = field.first else { continue }
                let value = String(decoding: field.dropFirst(), as: UTF8.self)
                switch tag {
                case UInt8(ascii: "p"):
                    pid = pid_t(value)
                case UInt8(ascii: "c"):
                    command = value
                case UInt8(ascii: "u"):
                    uid = uid_t(value)
                default:
                    break
                }
            }

            if let pid = pid {
                currentPID = pid
                if processes[pid] == nil {
                    processes[pid] = RawLsofProcess(pid: pid, command: command, uid: uid, handles: [])
                    order.append(pid)
                }
            } else {
                currentPID = nil
            }
        } else if firstByte == UInt8(ascii: "f") {
            flushHandle()
            var sawAccessField = false
            for field in fields {
                guard let tag = field.first else { continue }
                let value = String(decoding: field.dropFirst(), as: UTF8.self)
                switch tag {
                case UInt8(ascii: "f"):
                    currentFD = value
                case UInt8(ascii: "a"):
                    sawAccessField = true
                    currentAccess = parseAccessMode(value)
                case UInt8(ascii: "t"):
                    currentFileType = value
                case UInt8(ascii: "n"):
                    currentPath = value
                default:
                    break
                }
            }
            if !sawAccessField {
                currentAccess = .unknown
            }
            flushHandle()
        }
    }
    flushHandle()

    return order.compactMap { processes[$0] }
}

private func parseAccessMode(_ raw: String) -> AccessMode {
    switch raw.trimmingCharacters(in: .whitespaces) {
    case "":
        return .none
    case "r":
        return .read
    case "w":
        return .write
    case "u":
        return .readWrite
    default:
        return .unknown
    }
}

// MARK: - diskutil Dissenter & Error Classification

/// Extracts dissenter PID/path and optional parent PPID/path from `diskutil` output.
func parseDissenter(_ output: String) -> DissenterHint? {
    let lines = output.components(separatedBy: .newlines)
    var pid: pid_t?
    var name = ""
    var parentPID: pid_t?
    var parentName: String?

    let dissenterRegex = try? NSRegularExpression(
        pattern: #"dissented by PID\s+(\d+)\s*(?:\(([^)]*)\))?"#,
        options: [.caseInsensitive]
    )
    let parentRegex = try? NSRegularExpression(
        pattern: #"Dissenter parent PPID\s+(\d+)\s*(?:\(([^)]*)\))?"#,
        options: [.caseInsensitive]
    )

    for line in lines {
        let nsLine = line as NSString
        let range = NSRange(location: 0, length: nsLine.length)
        if pid == nil, let match = dissenterRegex?.firstMatch(in: line, range: range),
           match.range(at: 1).location != NSNotFound,
           let parsedPID = pid_t(nsLine.substring(with: match.range(at: 1)))
        {
            pid = parsedPID
            if match.numberOfRanges > 2, match.range(at: 2).location != NSNotFound {
                name = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            }
        }
        if parentPID == nil, let match = parentRegex?.firstMatch(in: line, range: range),
           match.range(at: 1).location != NSNotFound,
           let parsedPPID = pid_t(nsLine.substring(with: match.range(at: 1)))
        {
            parentPID = parsedPPID
            if match.numberOfRanges > 2, match.range(at: 2).location != NSNotFound {
                parentName = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            }
        }
    }

    guard let foundPID = pid else { return nil }
    return DissenterHint(pid: foundPID, nameOrPath: name, parentPID: parentPID, parentNameOrPath: parentName)
}

/// Maps DiskArbitration status codes and `diskutil` text to a structured failure class.
/// Explicit permanent errors (permission, I/O, not found) always win over generic text,
/// and generic "could not be unmounted" without positive busy/veto evidence returns `.unknown`.
func classifyDiskError(
    daStatus: Int32? = nil,
    statusString: String? = nil,
    cliOutput: String = "",
    timedOut: Bool = false
) -> EjectFailureClass {
    if timedOut {
        return .timedOut
    }

    if let code = daStatus {
        let u = UInt32(bitPattern: code)
        // Decode DiskArbitration DAReturn values and unix_err(errno) values (0xC000 | errno).
        switch u {
        case 0xF8DA0002: // kDAReturnBusy
            return .busy
        case 0xF8DA0004: // kDAReturnExclusiveAccess
            return .vetoed
        case 0xF8DA0008, 0xF8DA0009: // kDAReturnNotPermitted / kDAReturnNotPrivileged
            return .permissionDenied
        case 0xF8DA0007: // kDAReturnNotMounted
            return .notMounted
        case 0xF8DA0006: // kDAReturnNotFound
            return .disconnected
        default:
            // Mach/Darwin unix_err(errno) = err_local (0x3F<<26) or 0xC000 | errno (0x0000C000 + errno)
            if (u & 0xFFFF_FF00) == 0x0000_C000 {
                let posixErrno = Int32(u & 0xFF)
                switch posixErrno {
                case EBUSY:
                    return .busy
                case EPERM, EACCES:
                    return .permissionDenied
                case EIO, ENXIO, ENODEV:
                    return .ioError
                case ETIMEDOUT:
                    return .timedOut
                case ENOENT:
                    return .disconnected
                default:
                    break
                }
            }
        }
    }

    let combined = ([statusString ?? "", cliOutput].joined(separator: "\n")).lowercased()

    // 1. Explicit permanent / non-busy errors take precedence over generic messages.
    if combined.contains("not permitted") || combined.contains("permission denied")
        || combined.contains("must be root") || combined.contains("not privileged")
        || combined.contains("privileges")
    {
        return .permissionDenied
    }
    if combined.contains("input/output error") || combined.contains("i/o error")
        || combined.contains("device error") || combined.contains("media error")
    {
        return .ioError
    }
    if combined.contains("timed out") || combined.contains("timeout") {
        return .timedOut
    }
    if combined.contains("unable to find disk") || combined.contains("no such disk")
        || combined.contains("not found") || combined.contains("disappeared")
    {
        return .disconnected
    }
    if combined.contains("not mounted") || combined.contains("already unmounted") {
        return .notMounted
    }

    // 2. Require positive busy or veto evidence before authorizing remediation.
    if combined.contains("dissented by pid") || combined.contains("resource busy")
        || combined.contains("is currently in use") || combined.contains("in use by")
        || combined.contains("failed to unmount: dissented")
    {
        return .busy
    }
    if combined.contains("exclusive access") || combined.contains("vetoed") || combined.contains("dissented") {
        return .vetoed
    }
    return .unknown
}

// MARK: - hdiutil info -plist Parser

enum HdiutilParseError: Error, Equatable {
    case invalidPlist
    case missingImagesArray
}

/// Finds mounted disk images whose backing `image-path` resides on any of the given volumes.
/// Distinguishes malformed plist output (returns `.failure`) from an empty mounted-image list (`.success([])`).
/// When `verifyBackingFSID` is provided, verifies the backing file's actual `statfs` filesystem ID
/// matches one of the target volumes (preventing misattribution of a separate filesystem mounted
/// beneath a target drive's path).
func parseNestedDiskImages(
    fromHdiutilPlist data: Data,
    volumePaths: [String],
    resolveIdentity: ((String) -> DriveIdentity?)? = nil,
    verifyBackingFSID: ((String) -> Bool)? = nil
) -> Result<[NestedDiskImage], HdiutilParseError> {
    guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
        return .failure(.invalidPlist)
    }
    guard let images = plist["images"] as? [[String: Any]] else {
        return .failure(.missingImagesArray)
    }
    guard !volumePaths.isEmpty else { return .success([]) }

    let normalizedRoots = volumePaths.map { normalizeDirectoryPrefix($0) }
    var results: [NestedDiskImage] = []

    for image in images {
        guard let imagePath = image["image-path"] as? String else { continue }
        let resolvedImage = URL(fileURLWithPath: imagePath).standardizedFileURL.path
        let isInsideVolume = normalizedRoots.contains { root in
            resolvedImage == root.dropLast() || resolvedImage.hasPrefix(root)
        }
        guard isInsideVolume else { continue }
        if let verifyFS = verifyBackingFSID, !verifyFS(resolvedImage) {
            continue
        }

        let entities = image["system-entities"] as? [[String: Any]] ?? []
        var wholeDisk: String?
        var mountPoints: [String] = []

        for entity in entities {
            if let mp = entity["mount-point"] as? String, !mp.isEmpty {
                mountPoints.append(mp)
            }
            if wholeDisk == nil, let devEntry = entity["dev-entry"] as? String {
                let raw = devEntry.replacingOccurrences(of: "/dev/", with: "")
                if let whole = wholeDiskBSDName(of: raw) {
                    wholeDisk = whole
                }
            }
        }

        if let bsd = wholeDisk {
            results.append(NestedDiskImage(
                imagePath: imagePath,
                attachedWholeDiskBSD: bsd,
                attachedIdentity: resolveIdentity?(bsd),
                mountPoints: mountPoints.sorted()
            ))
        }
    }

    return .success(results.sorted { $0.imagePath < $1.imagePath })
}

func normalizeDirectoryPrefix(_ path: String) -> String {
    let std = URL(fileURLWithPath: path).standardizedFileURL.path
    return std.hasSuffix("/") ? std : std + "/"
}

func wholeDiskBSDName(of identifier: String) -> String? {
    let cleaned = identifier.replacingOccurrences(of: "/dev/", with: "")
    guard let range = cleaned.range(of: "^disk[0-9]+", options: .regularExpression) else { return nil }
    return String(cleaned[range])
}

// MARK: - tmutil Plist Parser

/// Parses `tmutil status -X` and `tmutil destinationinfo -X`.
/// Only confirms `targetsThisDrive` when the ACTIVE backup session's destination
/// (via `DestinationMountPoint` or `DestinationID` in `status -X`) matches one of `volumePaths`,
/// preventing ejecting drive A from offering to cancel a backup running on drive B.
func parseTimeMachineState(
    statusPlist: Data?,
    destinationInfoPlist: Data?,
    volumePaths: [String]
) -> TimeMachineState {
    guard let statusData = statusPlist,
          let statusDict = try? PropertyListSerialization.propertyList(from: statusData, format: nil) as? [String: Any]
    else {
        return TimeMachineState(
            status: .unknown,
            isRunning: false,
            percent: nil,
            activeDestinationMountPoint: nil,
            targetsThisDrive: false,
            destinationMountPoints: []
        )
    }

    let running: Bool
    if let r = statusDict["Running"] as? Bool {
        running = r
    } else if let r = statusDict["Running"] as? Int {
        running = r != 0
    } else {
        // Missing or malformed Running field -> fail closed as .unknown, NEVER .idle!
        return TimeMachineState(
            status: .unknown,
            isRunning: false,
            percent: nil,
            activeDestinationMountPoint: nil,
            targetsThisDrive: false,
            destinationMountPoints: []
        )
    }
    var percent: Double?
    if let p = statusDict["Percent"] as? Double, p >= 0 {
        percent = p
    }

    var destinations: [String] = []
    var mountPointByID: [String: String] = [:]
    if let destData = destinationInfoPlist,
       let dict = try? PropertyListSerialization.propertyList(from: destData, format: nil) as? [String: Any],
       let list = dict["Destinations"] as? [[String: Any]]
    {
        for dest in list {
            if let mp = dest["MountPoint"] as? String, !mp.isEmpty {
                let norm = URL(fileURLWithPath: mp).standardizedFileURL.path
                destinations.append(norm)
                if let id = dest["ID"] as? String, !id.isEmpty {
                    mountPointByID[id] = norm
                }
            }
        }
    }

    var activeMountPoint: String?
    if let rawMP = statusDict["DestinationMountPoint"] as? String, !rawMP.isEmpty {
        activeMountPoint = URL(fileURLWithPath: rawMP).standardizedFileURL.path
    } else if let destID = statusDict["DestinationID"] as? String, let mapped = mountPointByID[destID] {
        activeMountPoint = mapped
    }

    let volSet = Set(volumePaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
    let confirmedTarget = running && (activeMountPoint.map { volSet.contains($0) } ?? false)

    let probeStatus: TimeMachineProbeStatus
    if !running {
        probeStatus = .idle
    } else if confirmedTarget {
        probeStatus = .runningConfirmedTarget
    } else {
        probeStatus = .runningOtherOrUnconfirmedTarget
    }

    return TimeMachineState(
        status: probeStatus,
        isRunning: running,
        percent: percent,
        activeDestinationMountPoint: activeMountPoint,
        targetsThisDrive: confirmedTarget,
        destinationMountPoints: destinations.sorted()
    )
}

// MARK: - CLI Argument Parsing

enum CLICommand: Equatable {
    case gui
    case help
    case version
    case list(json: Bool)
    case inspect(target: String, json: Bool)
    case eject(target: String, expectIdentity: String?, ejectOnly: Bool, options: EjectOptions, wait: Bool, waitTimeout: TimeInterval?, json: Bool)
    case login(LoginAction)
}

enum LoginAction: String, Equatable {
    case on
    case off
    case status
}

enum CLIParseError: Error, Equatable {
    case message(String)
}

func parseCLIArguments(_ args: [String]) -> Result<CLICommand, CLIParseError> {
    // Drop argv[0]
    let tokens = Array(args.dropFirst())
    if tokens.isEmpty {
        return .success(.gui)
    }

    var idx = 0
    var mode: String?
    var target: String?
    var expectIdentity: String?
    var ejectOnly = false
    var loginArg: String?
    var json = false
    var wait = false
    var timeoutExplicit = false
    var waitTimeout: TimeInterval? = 300.0
    var options = EjectOptions()

    while idx < tokens.count {
        let token = tokens[idx]
        switch token {
        case "-h", "--help":
            return .success(.help)
        case "--version":
            return .success(.version)
        case "--list":
            guard mode == nil else { return .failure(.message("Cannot combine --list with \(mode!).")) }
            mode = "--list"
        case "--inspect":
            guard mode == nil else { return .failure(.message("Cannot combine --inspect with \(mode!).")) }
            if idx + 2 < tokens.count && tokens[idx + 1] == "--" {
                mode = "--inspect"
                idx += 2
                target = tokens[idx]
            } else {
                guard idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") else {
                    return .failure(.message("--inspect requires a volume name, mount path, or disk ID."))
                }
                mode = "--inspect"
                idx += 1
                target = tokens[idx]
            }
        case "--eject":
            guard mode == nil else { return .failure(.message("Cannot combine --eject with \(mode!).")) }
            if idx + 2 < tokens.count && tokens[idx + 1] == "--" {
                mode = "--eject"
                idx += 2
                target = tokens[idx]
            } else {
                guard idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") else {
                    return .failure(.message("--eject requires a volume name, mount path, or disk ID."))
                }
                mode = "--eject"
                idx += 1
                target = tokens[idx]
            }
        case "--login":
            guard mode == nil else { return .failure(.message("Cannot combine --login with \(mode!).")) }
            guard idx + 1 < tokens.count else {
                return .failure(.message("--login requires one of: on, off, status."))
            }
            mode = "--login"
            idx += 1
            loginArg = tokens[idx]
        case "--json":
            json = true
        case "--wait":
            wait = true
        case "--dry-run":
            options.dryRun = true
        case "--no-auto-stop":
            options.autoStopSafeIndexers = false
        case "--quit-apps":
            options.quitApps = true
        case "--stop-analysis", "--stop-apple-services":
            options.stopAnalysisServices = true
        case "--stop-cli":
            options.stopCLIProcesses = true
        case "--eject-nested-images":
            options.ejectNestedImages = true
        case "--stop-backup":
            options.stopTimeMachineBackup = true
        case "--close-finder":
            options.closeFinderWindows = true
        case "--eject-only":
            ejectOnly = true
        case "--expect-identity":
            guard idx + 1 < tokens.count, !tokens[idx + 1].hasPrefix("-") else {
                return .failure(.message("--expect-identity requires an identity token (e.g. attach:0x<hex>,media:<UUID>, as printed by a failed eject)."))
            }
            idx += 1
            expectIdentity = tokens[idx]
        case "--timeout":
            guard idx + 1 < tokens.count else {
                return .failure(.message("--timeout requires a number of seconds (0 for no timeout)."))
            }
            idx += 1
            guard let seconds = Double(tokens[idx]), seconds >= 0, seconds.isFinite else {
                return .failure(.message("Invalid --timeout value '\(tokens[idx])'. Expected a non-negative number."))
            }
            timeoutExplicit = true
            waitTimeout = seconds == 0 ? nil : seconds
        default:
            // Ignore macOS LaunchServices `-psn_...` argument when launched from Finder/LaunchServices.
            if token.hasPrefix("-psn_") && mode == nil && tokens.count == 1 {
                return .success(.gui)
            }
            return .failure(.message("Unknown argument: \(token). Run with --help for usage."))
        }
        idx += 1
    }

    switch mode {
    case "--list":
        if wait || options.dryRun || options.quitApps || options.stopAnalysisServices
            || options.stopCLIProcesses || options.ejectNestedImages || options.stopTimeMachineBackup
            || options.closeFinderWindows
        {
            return .failure(.message("Eject-only flags cannot be used with --list."))
        }
        return .success(.list(json: json))

    case "--inspect":
        if wait || options.dryRun || options.quitApps || options.stopAnalysisServices
            || options.stopCLIProcesses || options.ejectNestedImages || options.stopTimeMachineBackup
            || options.closeFinderWindows
        {
            return .failure(.message("Eject-only flags cannot be used with --inspect."))
        }
        return .success(.inspect(target: target!, json: json))

    case "--eject":
        let hasActionFlags = options.quitApps || options.stopAnalysisServices || options.stopCLIProcesses
            || options.ejectNestedImages || options.stopTimeMachineBackup || options.closeFinderWindows
        if wait && hasActionFlags {
            return .failure(.message("--wait is a passive wait mode and cannot be combined with active stop/quit flags."))
        }
        if wait && options.dryRun {
            return .failure(.message("--wait cannot be combined with --dry-run."))
        }
        if ejectOnly && (wait || options.dryRun || hasActionFlags) {
            return .failure(.message("--eject-only cannot be combined with --wait, --dry-run, or stop/quit flags."))
        }
        if ejectOnly && expectIdentity == nil {
            return .failure(.message("--eject-only requires --expect-identity <token> to guarantee the original attachment is targeted."))
        }
        if timeoutExplicit && !wait {
            return .failure(.message("--timeout can only be used together with --wait."))
        }
        return .success(.eject(target: target!, expectIdentity: expectIdentity, ejectOnly: ejectOnly, options: options, wait: wait, waitTimeout: waitTimeout, json: json))

    case "--login":
        if json || wait || options.dryRun {
            return .failure(.message("Extra flags cannot be combined with --login."))
        }
        guard let raw = loginArg, let action = LoginAction(rawValue: raw) else {
            return .failure(.message("Invalid --login argument '\(loginArg ?? "")'. Expected: on, off, or status."))
        }
        return .success(.login(action))

    default:
        return .failure(.message("Missing command (--list, --inspect, --eject, or --login). Run with --help for usage."))
    }
}
