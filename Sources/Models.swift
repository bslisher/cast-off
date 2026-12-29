import Darwin
import Foundation

// MARK: - App Metadata & Exit Codes

enum AppInfo {
    static let fallbackVersion = "1.0.0-rc1"
    static let bundleIdentifier = "io.github.bslisher.CastOff"
    static let repositoryURL = URL(string: "https://github.com/bslisher/cast-off")!
    static let websiteURL = URL(string: "https://bslisher.github.io/cast-off/")!

    static var version: String {
        if let bundleVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !bundleVersion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return bundleVersion
        }
        return fallbackVersion
    }

    static var buildNumber: String? {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    }
}

enum ExitCode: Int32 {
    case success = 0
    case failed = 1
    case blocked = 2
    case disconnected = 3
    case unmountedButEjectFailed = 4
    case timedOut = 5
    case usage = 64
    case refused = 77
}

// MARK: - Disk & Volume Identity

struct Volume: Equatable, Hashable, Codable {
    let name: String
    let path: String
    let bsdName: String
    let volumeUUID: String?
    let fsidVal0: Int32
    let fsidVal1: Int32
    /// Informational capacity metrics for UI/CLI display. Intentionally excluded from
    /// `Equatable` and `Hashable` so normal free-space fluctuations during background writes
    /// never invalidate attachment/inventory identity checks in `EjectEngine`.
    let totalCapacityBytes: Int64?
    let availableCapacityBytes: Int64?

    init(
        name: String,
        path: String,
        bsdName: String,
        volumeUUID: String?,
        fsidVal0: Int32,
        fsidVal1: Int32,
        totalCapacityBytes: Int64? = nil,
        availableCapacityBytes: Int64? = nil
    ) {
        self.name = name
        self.path = path
        self.bsdName = bsdName
        self.volumeUUID = volumeUUID
        self.fsidVal0 = fsidVal0
        self.fsidVal1 = fsidVal1
        self.totalCapacityBytes = totalCapacityBytes
        self.availableCapacityBytes = availableCapacityBytes
    }

    private enum CodingKeys: String, CodingKey {
        case name, path, bsdName, volumeUUID, fsidVal0, fsidVal1, totalCapacityBytes, availableCapacityBytes
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.path = try c.decode(String.self, forKey: .path)
        self.bsdName = try c.decode(String.self, forKey: .bsdName)
        self.volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        self.fsidVal0 = try c.decode(Int32.self, forKey: .fsidVal0)
        self.fsidVal1 = try c.decode(Int32.self, forKey: .fsidVal1)
        self.totalCapacityBytes = try c.decodeIfPresent(Int64.self, forKey: .totalCapacityBytes)
        self.availableCapacityBytes = try c.decodeIfPresent(Int64.self, forKey: .availableCapacityBytes)
    }

    static func == (lhs: Volume, rhs: Volume) -> Bool {
        lhs.name == rhs.name
            && lhs.path == rhs.path
            && lhs.bsdName == rhs.bsdName
            && lhs.volumeUUID == rhs.volumeUUID
            && lhs.fsidVal0 == rhs.fsidVal0
            && lhs.fsidVal1 == rhs.fsidVal1
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(path)
        hasher.combine(bsdName)
        hasher.combine(volumeUUID)
        hasher.combine(fsidVal0)
        hasher.combine(fsidVal1)
    }

    var storageSummary: String? {
        formatVolumeCapacity(totalBytes: totalCapacityBytes, availableBytes: availableCapacityBytes)
    }
}

func formatByteCount(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = bytes >= 1_000_000 ? [.useMB, .useGB, .useTB, .usePB] : [.useKB, .useMB]
    formatter.includesUnit = true
    formatter.isAdaptive = true
    return formatter.string(fromByteCount: max(0, bytes))
}

func formatVolumeCapacity(totalBytes: Int64?, availableBytes: Int64?) -> String? {
    guard let total = totalBytes, total > 0 else { return nil }
    let totalStr = formatByteCount(total)
    if let avail = availableBytes, avail >= 0 {
        let clampedAvail = min(avail, total)
        return "\(formatByteCount(clampedAvail)) free of \(totalStr)"
    }
    return totalStr
}

/// Captures the unique physical attachment of a disk so a recycled BSD name
/// (e.g. `disk4`) or reused mount path (e.g. `/Volumes/Untitled`) is never confused
/// with the original medium.
struct DriveIdentity: Equatable, Hashable, Codable {
    let bsdName: String
    let devicePath: String?
    let mediaUUID: String?
    let appearanceTime: Double?
    let volumeUUIDs: [String]
    /// When true (e.g. an identity-bound `--expect-identity` retry), matching MUST verify
    /// an exact `appearanceTime` on both sides and may not fall back to `mediaUUID` alone.
    let requireExactAttachment: Bool

    init(
        bsdName: String,
        devicePath: String?,
        mediaUUID: String?,
        appearanceTime: Double?,
        volumeUUIDs: [String],
        requireExactAttachment: Bool = false
    ) {
        self.bsdName = bsdName
        self.devicePath = devicePath
        self.mediaUUID = mediaUUID
        self.appearanceTime = appearanceTime
        self.volumeUUIDs = volumeUUIDs
        self.requireExactAttachment = requireExactAttachment
    }

    private enum CodingKeys: String, CodingKey {
        case bsdName, devicePath, mediaUUID, appearanceTime, volumeUUIDs, requireExactAttachment
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bsdName = try c.decode(String.self, forKey: .bsdName)
        self.devicePath = try c.decodeIfPresent(String.self, forKey: .devicePath)
        self.mediaUUID = try c.decodeIfPresent(String.self, forKey: .mediaUUID)
        self.appearanceTime = try c.decodeIfPresent(Double.self, forKey: .appearanceTime)
        self.volumeUUIDs = try c.decodeIfPresent([String].self, forKey: .volumeUUIDs) ?? []
        self.requireExactAttachment = try c.decodeIfPresent(Bool.self, forKey: .requireExactAttachment) ?? false
    }

    /// True only when at least one per-medium or per-attachment unique anchor is present.
    /// `bsdName` and `devicePath` alone can be reused across unplug/replug on the same port,
    /// so they do not qualify by themselves.
    var hasStrongIdentity: Bool {
        if requireExactAttachment {
            return appearanceTime != nil
        }
        return mediaUUID != nil || appearanceTime != nil || !volumeUUIDs.isEmpty
    }

    /// True if `other` represents the exact same physical attachment.
    /// Fails closed when per-attachment anchors are missing or disagree.
    func matches(_ other: DriveIdentity) -> Bool {
        guard bsdName == other.bsdName else { return false }
        guard hasStrongIdentity && other.hasStrongIdentity else { return false }

        if let a = devicePath, let b = other.devicePath, a != b {
            return false
        }

        let strictAttach = requireExactAttachment || other.requireExactAttachment
        var hardwareOrAttachMatches = 0

        if let a = appearanceTime, let b = other.appearanceTime {
            guard a.bitPattern == b.bitPattern else { return false }
            hardwareOrAttachMatches += 1
        } else if strictAttach {
            // Strict retry mode refuses to fall back to mediaUUID when live appearanceTime is absent.
            return false
        }

        if let a = mediaUUID, let b = other.mediaUUID {
            guard a == b else { return false }
            hardwareOrAttachMatches += 1
        }

        if hardwareOrAttachMatches > 0 {
            return true
        }

        // Only rely on volumeUUIDs when neither mediaUUID nor appearanceTime was present on both sides.
        if !volumeUUIDs.isEmpty && !other.volumeUUIDs.isEmpty {
            return !Set(volumeUUIDs).intersection(other.volumeUUIDs).isEmpty
        }

        return false
    }

    /// True ONLY when two identities positively contradict each other on a shared anchor
    /// (different BSD name, different devicePath, different appearanceTime, different mediaUUID,
    /// or disjoint non-empty volumeUUIDs). Returns false when one side simply lacks an anchor
    /// (missing evidence != confirmed replacement).
    func hasContradictoryAnchor(with other: DriveIdentity) -> Bool {
        if bsdName != other.bsdName { return true }
        if let a = devicePath, let b = other.devicePath, a != b { return true }
        if let a = appearanceTime, let b = other.appearanceTime, a.bitPattern != b.bitPattern { return true }
        if let a = mediaUUID, let b = other.mediaUUID, a != b { return true }
        if !volumeUUIDs.isEmpty && !other.volumeUUIDs.isEmpty && Set(volumeUUIDs).isDisjoint(with: other.volumeUUIDs) {
            return true
        }
        return false
    }

    func requiringExactAttachment() -> DriveIdentity {
        DriveIdentity(
            bsdName: bsdName,
            devicePath: devicePath,
            mediaUUID: mediaUUID,
            appearanceTime: appearanceTime,
            volumeUUIDs: volumeUUIDs,
            requireExactAttachment: true
        )
    }

    var lockKey: String {
        let raw = mediaUUID ?? devicePath ?? bsdName
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let sanitized = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let str = String(sanitized)
        return String(str.suffix(80))
    }

    /// Per-attachment token for safe CLI retry commands (`--expect-identity <token>`).
    /// Losslessly encodes the exact IEEE-754 bit pattern of Disk Arbitration's `appearanceTime`
    /// (plus `mediaUUID` and `devicePath` when present) so even sub-millisecond attachment changes
    /// or cloned/reattached disks with the same UUID are rejected.
    var retryToken: String? {
        guard let ts = appearanceTime else { return nil }
        var parts = ["attach:0x" + String(ts.bitPattern, radix: 16)]
        if let uuid = mediaUUID, !uuid.isEmpty {
            parts.append("media:\(uuid)")
        }
        if let dev = devicePath, !dev.isEmpty {
            let encoded = dev.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~"))) ?? dev
            parts.append("dev:\(encoded)")
        }
        return parts.joined(separator: ",")
    }

    func matchesRetryToken(_ token: String) -> Bool {
        let components = token.split(separator: ",", omittingEmptySubsequences: true)
        guard !components.isEmpty else { return false }

        var sawAttach = false
        for comp in components {
            if comp.hasPrefix("attach:0x") {
                let hex = String(comp.dropFirst("attach:0x".count))
                guard let expectedBits = UInt64(hex, radix: 16),
                      let actual = appearanceTime,
                      actual.bitPattern == expectedBits
                else {
                    return false
                }
                sawAttach = true
            } else if comp.hasPrefix("media:") {
                let expected = String(comp.dropFirst("media:".count))
                guard !expected.isEmpty, mediaUUID == expected else { return false }
            } else if comp.hasPrefix("dev:") {
                let raw = String(comp.dropFirst("dev:".count))
                let expected = raw.removingPercentEncoding ?? raw
                guard !expected.isEmpty, devicePath == expected else { return false }
            } else {
                return false
            }
        }
        return sawAttach
    }
}

enum DiskTopology: String, Equatable, Hashable, Codable {
    case singleStore = "single_store"
    case multiStore = "multi_store"
    case unknown = "unknown"
}

/// Positive classification of the underlying medium so "Safe to unplug" is ONLY shown
/// when macOS positively identifies physical external hardware.
enum MediaKind: String, Equatable, Hashable, Codable {
    case physical
    case diskImage
    case unknown

    private static let diskImageProtocols: Set<String> = [
        "Disk Image",
        "Virtual Interface",
    ]

    private static let physicalProtocols: Set<String> = [
        "USB",
        "Thunderbolt",
        "FireWire",
        "Secure Digital",
        "SD",
        "SATA",
        "SAS",
        "PCI-Express",
        "NVMe",
        "SCSI",
        "ATAPI",
        "ATA",
        "Fibre Channel",
        "Apple Fabric",
    ]

    static func infer(protocolName: String?) -> MediaKind {
        guard let raw = protocolName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .unknown
        }
        if diskImageProtocols.contains(raw) {
            return .diskImage
        }
        if physicalProtocols.contains(raw) {
            return .physical
        }
        return .unknown
    }

    static func merge(live: MediaKind, fallback: MediaKind) -> MediaKind {
        if live == .diskImage || fallback == .diskImage { return .diskImage }
        if live != .unknown { return live }
        return fallback
    }
}

struct Drive: Equatable, Hashable, Codable {
    let id: String
    let identity: DriveIdentity
    let volumes: [Volume]
    let mediaName: String?
    let protocolName: String?
    let topology: DiskTopology
    /// Tri-state media classification: only `.physical` authorizes "Safe to unplug";
    /// `.diskImage` reports "Disk image detached"; `.unknown` reports neutral "Ejected".
    let mediaKind: MediaKind
    /// When this drive is a nested disk image mounted from an outer drive, records the outer
    /// drive's display name so recovery explicitly reminds the user to eject the outer drive.
    let nestedParentDriveName: String?

    var isDiskImage: Bool {
        mediaKind == .diskImage
    }

    var isVerifiedPhysical: Bool {
        mediaKind == .physical
    }

    init(
        id: String,
        identity: DriveIdentity,
        volumes: [Volume],
        mediaName: String?,
        protocolName: String?,
        topology: DiskTopology,
        mediaKind: MediaKind? = nil,
        isDiskImage: Bool? = nil,
        nestedParentDriveName: String? = nil
    ) {
        self.id = id
        self.identity = identity
        self.volumes = volumes
        self.mediaName = mediaName
        self.protocolName = protocolName
        self.topology = topology
        if let mediaKind {
            self.mediaKind = mediaKind
        } else if isDiskImage == true {
            self.mediaKind = .diskImage
        } else {
            self.mediaKind = MediaKind.infer(protocolName: protocolName)
        }
        self.nestedParentDriveName = nestedParentDriveName
    }

    private enum CodingKeys: String, CodingKey {
        case id, identity, volumes, mediaName, protocolName, topology, mediaKind, isDiskImage, nestedParentDriveName
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.identity = try c.decode(DriveIdentity.self, forKey: .identity)
        self.volumes = try c.decode([Volume].self, forKey: .volumes)
        self.mediaName = try c.decodeIfPresent(String.self, forKey: .mediaName)
        self.protocolName = try c.decodeIfPresent(String.self, forKey: .protocolName)
        self.topology = try c.decode(DiskTopology.self, forKey: .topology)
        if let decodedKind = try c.decodeIfPresent(MediaKind.self, forKey: .mediaKind) {
            self.mediaKind = decodedKind
        } else if (try c.decodeIfPresent(Bool.self, forKey: .isDiskImage)) == true {
            self.mediaKind = .diskImage
        } else {
            self.mediaKind = MediaKind.infer(protocolName: self.protocolName)
        }
        self.nestedParentDriveName = try c.decodeIfPresent(String.self, forKey: .nestedParentDriveName)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(identity, forKey: .identity)
        try c.encode(volumes, forKey: .volumes)
        try c.encodeIfPresent(mediaName, forKey: .mediaName)
        try c.encodeIfPresent(protocolName, forKey: .protocolName)
        try c.encode(topology, forKey: .topology)
        try c.encode(mediaKind, forKey: .mediaKind)
        try c.encodeIfPresent(nestedParentDriveName, forKey: .nestedParentDriveName)
    }

    /// Copy helper that preserves `mediaKind`, `nestedParentDriveName`, and all other fields
    /// unless explicitly overridden, preventing callers from accidentally dropping metadata.
    func with(
        id: String? = nil,
        identity: DriveIdentity? = nil,
        volumes: [Volume]? = nil,
        mediaName: String?? = nil,
        protocolName: String?? = nil,
        topology: DiskTopology? = nil,
        mediaKind: MediaKind? = nil,
        nestedParentDriveName: String?? = nil
    ) -> Drive {
        Drive(
            id: id ?? self.id,
            identity: identity ?? self.identity,
            volumes: volumes ?? self.volumes,
            mediaName: mediaName ?? self.mediaName,
            protocolName: protocolName ?? self.protocolName,
            topology: topology ?? self.topology,
            mediaKind: mediaKind ?? self.mediaKind,
            nestedParentDriveName: nestedParentDriveName ?? self.nestedParentDriveName
        )
    }

    var isMultiStore: Bool {
        topology != .singleStore
    }

    var name: String {
        if volumes.isEmpty {
            return mediaName ?? id
        }
        return volumes.map(\.name).joined(separator: ", ")
    }

    /// Appropriate SF Symbol reflecting media type and topology for menu items.
    var menuSymbolName: String {
        if isMultiStore {
            return "externaldrive.fill.badge.exclamationmark"
        }
        if mediaKind == .diskImage {
            return "opticaldiscdrive.fill"
        }
        if let proto = protocolName?.trimmingCharacters(in: .whitespacesAndNewlines),
           proto == "Secure Digital" || proto == "SD"
        {
            return "sdcard.fill"
        }
        return "externaldrive.fill"
    }

    /// Compact storage summary aggregated across volumes on this drive.
    /// For APFS volumes sharing a container, uses the maximum reported volume total so
    /// shared container space is not double-counted.
    var storageSummary: String? {
        let totals = volumes.compactMap(\.totalCapacityBytes).filter { $0 > 0 }
        guard let primaryTotal = totals.max() else { return nil }
        let avails = volumes.compactMap(\.availableCapacityBytes).filter { $0 >= 0 }
        if volumes.count == 1 {
            return formatVolumeCapacity(totalBytes: primaryTotal, availableBytes: avails.first)
        }
        // When multiple volumes share an APFS container they typically report identical totals;
        // if totals differ (distinct HFS+/ExFAT partitions), sum them.
        let distinctTotals = Set(totals)
        let combinedTotal: Int64 = distinctTotals.count == 1 ? primaryTotal : totals.reduce(0, +)
        let combinedAvail: Int64? = avails.isEmpty ? nil : (distinctTotals.count == 1 ? avails.min() : avails.reduce(0, +))
        return formatVolumeCapacity(totalBytes: combinedTotal, availableBytes: combinedAvail)
    }

    /// Concise secondary metadata line for menu subtitles (macOS 14+) and tooltips.
    var menuSubtitle: String? {
        var parts: [String] = []
        if isMultiStore {
            parts.append("Multi-disk container")
        } else if volumes.count > 1 {
            parts.append("\(volumes.count) volumes")
        }
        if let storage = storageSummary {
            parts.append(storage)
        }
        if mediaKind == .diskImage {
            parts.append("Disk Image")
        } else if let proto = protocolName?.trimmingCharacters(in: .whitespacesAndNewlines), !proto.isEmpty {
            parts.append(proto)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Persisted Recovery Codec & Attachment-Bound Tracker

/// Crash-safe, backwards-compatible codec for persisted recovery entries.
/// Only reserializes JSON object dictionaries (`[String: Any]`) on fallback so malformed
/// primitives (`null`, numbers, strings) can never trigger `NSInvalidArgumentException`.
enum RecoveryStoreCodec {
    static func decodeDrives(from data: Data) -> [Drive] {
        if let decoded = try? JSONDecoder().decode([Drive].self, from: data) {
            return decoded
        }
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
            return []
        }
        let decoder = JSONDecoder()
        return rawArray.compactMap { item in
            guard let dict = item as? [String: Any],
                  JSONSerialization.isValidJSONObject(dict),
                  let itemData = try? JSONSerialization.data(withJSONObject: dict)
            else {
                return nil
            }
            return try? decoder.decode(Drive.self, from: itemData)
        }
    }

    static func encodeDrives(_ drives: [Drive]) -> Data? {
        try? JSONEncoder().encode(drives)
    }
}

struct RecoveryAnnouncement: Equatable {
    let recordMessage: String
    let notificationTitle: String?
    let notificationBody: String?
}

/// Pure, attachment-bound, generation-tracked state machine shared by `AppDelegate` and unit tests:
/// - `unmountedPendingEject`: verified unmounted single-store disks eligible for Retry Physical Eject
/// - `pendingTimeoutDrives`: disks with a timed-out OS request in this session
/// - `unverifiedCandidates`: persisted entries loaded at startup awaiting live verification
///   (never offered in the menu until verified, and never erased when a probe is inconclusive)
///
/// The three maps are strictly mutually exclusive per `drive.id`, and every state change bumps a
/// per-disk monotonic generation so an older background reconciliation plan can never clobber a
/// newer request on the same attachment.
struct RecoveryTracker {
    private(set) var unmountedPendingEject: [String: Drive] = [:]
    private(set) var pendingTimeoutDrives: [String: Drive] = [:]
    private(set) var unverifiedCandidates: [String: Drive] = [:]
    private var generations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 1

    private mutating func bumpGeneration(for driveID: String) {
        generations[driveID] = nextGeneration
        nextGeneration &+= 1
    }

    var isEmpty: Bool {
        unmountedPendingEject.isEmpty && pendingTimeoutDrives.isEmpty && unverifiedCandidates.isEmpty
    }

    var needsPeriodicRecheck: Bool {
        !unverifiedCandidates.isEmpty || !pendingTimeoutDrives.isEmpty
    }

    var allPersistedDrives: [Drive] {
        var combined: [String: Drive] = unverifiedCandidates
        for (id, drive) in pendingTimeoutDrives {
            combined[id] = drive
        }
        for (id, drive) in unmountedPendingEject {
            combined[id] = drive
        }
        return Array(combined.values)
    }

    mutating func loadInitialCandidates(_ drives: [Drive]) {
        for drive in drives where drive.identity.hasStrongIdentity {
            if unmountedPendingEject[drive.id] == nil && pendingTimeoutDrives[drive.id] == nil {
                unverifiedCandidates[drive.id] = drive
                bumpGeneration(for: drive.id)
            }
        }
    }

    mutating func recordUnmountedPendingEject(_ drive: Drive) {
        unverifiedCandidates[drive.id] = nil
        pendingTimeoutDrives[drive.id] = nil
        unmountedPendingEject[drive.id] = drive
        bumpGeneration(for: drive.id)
    }

    mutating func recordPendingTimeout(_ drive: Drive) {
        // Mutually exclusive with `unmountedPendingEject` and `unverifiedCandidates`:
        // if a Retry Physical Eject times out, hide the stale retry item until the new request settles!
        unverifiedCandidates[drive.id] = nil
        unmountedPendingEject[drive.id] = nil
        pendingTimeoutDrives[drive.id] = drive
        bumpGeneration(for: drive.id)
    }

    mutating func clear(driveID: String) {
        unmountedPendingEject[driveID] = nil
        pendingTimeoutDrives[driveID] = nil
        unverifiedCandidates[driveID] = nil
        bumpGeneration(for: driveID)
    }

    struct SnapshotEntry {
        let drive: Drive
        let generation: UInt64
    }

    struct Snapshot {
        let pendingEject: [String: SnapshotEntry]
        let pendingTimeout: [String: SnapshotEntry]
        let unverified: [String: SnapshotEntry]

        var isEmpty: Bool {
            pendingEject.isEmpty && pendingTimeout.isEmpty && unverified.isEmpty
        }
    }

    func makeSnapshot() -> Snapshot {
        func wrap(_ map: [String: Drive]) -> [String: SnapshotEntry] {
            var out: [String: SnapshotEntry] = [:]
            for (id, drive) in map {
                out[id] = SnapshotEntry(drive: drive, generation: generations[id] ?? 0)
            }
            return out
        }
        return Snapshot(
            pendingEject: wrap(unmountedPendingEject),
            pendingTimeout: wrap(pendingTimeoutDrives),
            unverified: wrap(unverifiedCandidates)
        )
    }

    struct ReconciliationPlan {
        var removeEject: [(id: String, identity: DriveIdentity, generation: UInt64)] = []
        var promoteUnverified: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, liveDrive: Drive)] = []
        var removeUnverified: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64)] = []
        var promoteTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, liveDrive: Drive)] = []
        var multiStoreTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, liveDrive: Drive)] = []
        var unverifiableTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, drive: Drive)] = []
        var stillMountedTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, liveDrive: Drive)] = []
        var replacedTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, drive: Drive, replacementID: String)] = []
        var disappearedTimeout: [(id: String, expectedIdentity: DriveIdentity, generation: UInt64, drive: Drive)] = []

        var isEmpty: Bool {
            removeEject.isEmpty
                && promoteUnverified.isEmpty
                && removeUnverified.isEmpty
                && promoteTimeout.isEmpty
                && multiStoreTimeout.isEmpty
                && unverifiableTimeout.isEmpty
                && stillMountedTimeout.isEmpty
                && replacedTimeout.isEmpty
                && disappearedTimeout.isEmpty
        }
    }

    static func computePlan(snapshot: Snapshot, disk: DiskBackend) -> ReconciliationPlan {
        var plan = ReconciliationPlan()

        for (id, entry) in snapshot.pendingEject {
            let drive = entry.drive
            let strict = drive.with(identity: drive.identity.requiringExactAttachment())
            guard strict.identity.hasStrongIdentity else {
                plan.removeEject.append((id, drive.identity, entry.generation))
                continue
            }
            switch disk.verifyAttachment(for: strict) {
            case .disconnected, .replaced:
                plan.removeEject.append((id, drive.identity, entry.generation))
            case .present(let live):
                guard live.topology != .unknown else { continue }
                if !live.volumes.isEmpty || live.topology != .singleStore {
                    plan.removeEject.append((id, drive.identity, entry.generation))
                }
            }
        }

        for (id, entry) in snapshot.unverified {
            let candidate = entry.drive
            let strict = candidate.with(identity: candidate.identity.requiringExactAttachment())
            guard strict.identity.hasStrongIdentity else {
                // Candidate has no per-attachment timestamp — cannot safely offer Retry Physical Eject.
                plan.removeUnverified.append((id, candidate.identity, entry.generation))
                continue
            }
            switch disk.verifyAttachment(for: strict) {
            case .disconnected, .replaced:
                plan.removeUnverified.append((id, candidate.identity, entry.generation))
            case .present(let live):
                // Inconclusive snapshot MUST leave candidate in `unverifiedCandidates` for later re-probing!
                guard live.topology != .unknown else { continue }
                if live.volumes.isEmpty && live.topology == .singleStore {
                    plan.promoteUnverified.append((id, candidate.identity, entry.generation, live))
                } else {
                    plan.removeUnverified.append((id, candidate.identity, entry.generation))
                }
            }
        }

        for (id, entry) in snapshot.pendingTimeout {
            let drive = entry.drive
            if disk.isDiskPendingTimeout(drive) {
                continue
            }
            // Share the exact-attachment policy with CLI `reconcilePendingTimeoutOutcome`:
            // if the original attachment timestamp was never captured, do NOT fall back to a
            // non-strict probe (which could misreport disconnect or mistake a reattachment).
            let strict = drive.with(identity: drive.identity.requiringExactAttachment())
            guard strict.identity.hasStrongIdentity else {
                plan.unverifiableTimeout.append((id, drive.identity, entry.generation, drive))
                continue
            }
            switch disk.verifyAttachment(for: strict) {
            case .disconnected:
                plan.disappearedTimeout.append((id, drive.identity, entry.generation, drive))
            case .replaced(let replacement):
                plan.replacedTimeout.append((id, drive.identity, entry.generation, drive, replacement.id))
            case .present(let live):
                guard live.topology != .unknown else { continue }
                if live.volumes.isEmpty && live.topology == .singleStore {
                    plan.promoteTimeout.append((id, drive.identity, entry.generation, live))
                } else if live.volumes.isEmpty {
                    plan.multiStoreTimeout.append((id, drive.identity, entry.generation, live))
                } else {
                    plan.stillMountedTimeout.append((id, drive.identity, entry.generation, live))
                }
            }
        }

        return plan
    }

    mutating func apply(_ plan: ReconciliationPlan) -> (changed: Bool, announcements: [RecoveryAnnouncement]) {
        var changed = false
        var announcements: [RecoveryAnnouncement] = []

        func matches(_ map: [String: Drive], id: String, identity: DriveIdentity, generation: UInt64) -> Bool {
            map[id]?.identity == identity && (generations[id] ?? 0) == generation
        }

        for item in plan.removeEject {
            if matches(unmountedPendingEject, id: item.id, identity: item.identity, generation: item.generation) {
                unmountedPendingEject[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
            }
        }

        for item in plan.removeUnverified {
            if matches(unverifiedCandidates, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                unverifiedCandidates[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
            }
        }

        for item in plan.promoteUnverified {
            if matches(unverifiedCandidates, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                unverifiedCandidates[item.id] = nil
                unmountedPendingEject[item.id] = item.liveDrive
                bumpGeneration(for: item.id)
                changed = true
            }
        }

        for item in plan.unverifiableTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
                let extra = item.drive.nestedParentDriveName.map { " Outer drive \($0) was not ejected." } ?? ""
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.drive.name): pending macOS request finished, but exact attachment could not be verified — check Disk Utility before unplugging.\(extra)",
                    notificationTitle: "\(item.drive.name) — check Disk Utility",
                    notificationBody: "The pending macOS disk request finished, but Cast Off could not verify the exact attachment. Check Disk Utility before unplugging.\(extra)"
                ))
            }
        }

        for item in plan.replacedTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
                let detail = (item.replacementID == item.drive.id)
                    ? "\(item.drive.id) is now occupied by a different disk"
                    : "no longer attached (another disk \(item.replacementID) mounted at its volume path)"
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.drive.name): pending macOS request finished; \(detail)",
                    notificationTitle: nil,
                    notificationBody: nil
                ))
            }
        }

        for item in plan.stillMountedTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.liveDrive.name): pending macOS request finished (still mounted)",
                    notificationTitle: "\(item.liveDrive.name) is still mounted",
                    notificationBody: "The pending macOS disk request finished without unmounting this drive."
                ))
            }
        }

        for item in plan.multiStoreTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
                let extra = item.liveDrive.nestedParentDriveName.map { " Eject \($0) separately before unplugging." } ?? ""
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.liveDrive.name): unmounted after timeout, still attached (check Disk Utility before unplugging)\(extra)",
                    notificationTitle: "\(item.liveDrive.name) unmounted — check Disk Utility",
                    notificationBody: "The pending macOS disk request finished leaving this disk unmounted but still attached and ineligible for automatic retry. Verify in Disk Utility before unplugging.\(extra)"
                ))
            }
        }

        for item in plan.promoteTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                unmountedPendingEject[item.id] = item.liveDrive
                bumpGeneration(for: item.id)
                changed = true
                let extra = item.liveDrive.nestedParentDriveName.map { " (eject \($0) separately)" } ?? ""
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.liveDrive.name): unmounted after timeout — ready for Retry Physical Eject\(extra)",
                    notificationTitle: "\(item.liveDrive.name) unmounted — retry physical eject",
                    notificationBody: "Click Retry Physical Eject in the Cast Off menu before unplugging.\(extra)"
                ))
            }
        }

        for item in plan.disappearedTimeout {
            if matches(pendingTimeoutDrives, id: item.id, identity: item.expectedIdentity, generation: item.generation) {
                pendingTimeoutDrives[item.id] = nil
                bumpGeneration(for: item.id)
                changed = true
                let extra = item.drive.nestedParentDriveName.map { " Eject \($0) separately before unplugging." } ?? ""
                announcements.append(RecoveryAnnouncement(
                    recordMessage: "\(item.drive.name): no longer attached after pending macOS request\(extra)",
                    notificationTitle: "\(item.drive.name) is no longer attached",
                    notificationBody: "The pending macOS disk request has finished.\(extra)"
                ))
            }
        }

        return (changed, announcements)
    }
}

// MARK: - Process & Holder Models

enum AccessMode: String, Equatable, Hashable, Codable {
    case read
    case write
    case readWrite
    case none
    case unknown

    var isWriting: Bool {
        self == .write || self == .readWrite
    }
}

struct OpenFileHandle: Equatable, Hashable, Codable {
    let fdType: String
    let fileType: String
    let accessMode: AccessMode
    let path: String

    var isCurrentDirectory: Bool {
        fdType == "cwd" || fdType == "rtd"
    }

    var isMemoryMapped: Bool {
        fdType == "txt" || fdType == "mem"
    }

    /// True only when the handle is affirmatively read-only, or is a non-writable
    /// descriptor class (`cwd`, `rtd`, `txt`) whose access field is legitimately blank.
    /// Numbered descriptors with blank/unknown access mode are treated as NOT verified read-only.
    var isAffirmativelyNonWriting: Bool {
        if accessMode == .read { return true }
        if accessMode == .none {
            return fdType == "cwd" || fdType == "rtd" || fdType == "txt"
        }
        return false
    }
}

struct ProcessInstanceID: Equatable, Hashable, Codable {
    let pid: pid_t
    let startTimeSec: Int64
    let startTimeUsec: Int32
    let executablePath: String
}

enum HolderCategory: String, Equatable, Hashable, Codable {
    /// Verified Apple-signed stateless indexer/thumbnailer under `/System/Library/`
    /// owned by the current user with read-only handles. Eligible for single automatic
    /// graceful `SIGTERM`.
    case appleStatelessIndexer

    /// Verified Apple-signed user analysis/preview service (e.g. `photoanalysisd`,
    /// `mediaanalysisd`, `QuickLookUIService`). Requires explicit user confirmation.
    case appleAnalysisService

    /// Regular macOS GUI application (excluding Finder and Cast Off). Stopped nicely
    /// via `NSRunningApplication.terminate()` only after user confirmation.
    case guiApp

    /// Finder (windows open on volume, without active `DesktopServicesHelper` copy).
    case finder

    /// Active Finder file copy/move (`DesktopServicesHelper`). Never stopped.
    case finderCopy

    /// Interactive shell (`zsh`, `bash`, etc.) with its working directory on the drive.
    /// Never signaled; user should `cd` off the volume.
    case shell

    /// User-owned non-shell CLI or background process (e.g. `tail`, `rsync`, `python3`).
    /// Never auto-stopped; eligible for explicit user-confirmed `SIGTERM`.
    case cliProcess

    /// Spotlight system daemon (`mds`, `mds_stores`). Never signaled by Cast Off.
    case spotlightDaemon

    /// Time Machine (`backupd` / `backupd-helper`). Never signaled; stopped only via
    /// user-confirmed `tmutil stopbackup`.
    case timeMachine

    /// Protected system or other-user daemon (`photolibraryd`, `fseventsd`, `revisiond`,
    /// root/other-user processes, unknown processes). Never signaled.
    case protectedDaemon
}

enum EvidenceSource: String, Equatable, Hashable, Codable {
    case dissenter
    case lsof
    case both
    case timeMachineStatus
}

struct Holder: Equatable, Hashable, Codable {
    let pid: pid_t
    let uid: uid_t?
    let processName: String
    let displayName: String
    let executablePath: String?
    let bundleIdentifier: String?
    let owningAppPID: pid_t?
    let owningAppName: String?
    let owningAppInstanceID: ProcessInstanceID?
    let instanceID: ProcessInstanceID?
    let category: HolderCategory
    let source: EvidenceSource
    let isAppleSigned: Bool
    let handles: [OpenFileHandle]
    let guidance: String

    var hasOpenWrites: Bool {
        handles.contains { $0.accessMode.isWriting }
    }

    /// True only when every observed open handle on the drive is affirmatively non-writing
    /// (read-only or non-writable descriptor class like `cwd`/`rtd`/`txt`), and at least one handle was observed.
    var hasVerifiedReadOnlyHandles: Bool {
        !handles.isEmpty && handles.allSatisfy(\.isAffirmativelyNonWriting)
    }

    var isAutoStoppable: Bool {
        category == .appleStatelessIndexer
            && isAppleSigned
            && hasVerifiedReadOnlyHandles
            && instanceID != nil
    }

    var samplePaths: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for h in handles where !h.path.isEmpty {
            if seen.insert(h.path).inserted {
                result.append(h.path)
                if result.count >= 3 { break }
            }
        }
        return result
    }
}

struct NestedDiskImage: Equatable, Hashable, Codable {
    let imagePath: String
    let attachedWholeDiskBSD: String
    let attachedIdentity: DriveIdentity?
    let mountPoints: [String]
}

enum TimeMachineProbeStatus: String, Equatable, Hashable, Codable {
    case idle
    case runningConfirmedTarget
    case runningOtherOrUnconfirmedTarget
    case unknown
}

struct TimeMachineState: Equatable, Hashable, Codable {
    let status: TimeMachineProbeStatus
    let isRunning: Bool
    let percent: Double?
    let activeDestinationMountPoint: String?
    let targetsThisDrive: Bool
    let destinationMountPoints: [String]

    var canSafelyOfferStop: Bool {
        status == .runningConfirmedTarget && isRunning && targetsThisDrive
    }
}

enum ScanCompleteness: String, Equatable, Hashable, Codable {
    case completeForCurrentUser
    case partial
    case timedOut
    case failed
}

struct DissenterHint: Equatable, Hashable, Codable {
    let pid: pid_t
    let nameOrPath: String
    let parentPID: pid_t?
    let parentNameOrPath: String?
}

struct DriveInspection: Equatable, Codable {
    let drive: Drive
    let holders: [Holder]
    let nestedDiskImages: [NestedDiskImage]
    let timeMachine: TimeMachineState
    let scanCompleteness: ScanCompleteness
    let scanDiagnostics: [String]
    let dissenter: DissenterHint?
}

// MARK: - Error Classification & Actions

enum EjectFailureClass: String, Equatable, Hashable, Codable {
    case busy = "busy"
    case vetoed = "vetoed"
    case permissionDenied = "permission_denied"
    case ioError = "io_error"
    case timedOut = "timed_out"
    case notMounted = "not_mounted"
    case disconnected = "disconnected"
    case replaced = "replaced"
    case unsupportedTopology = "unsupported_topology"
    case alreadyInProgress = "already_in_progress"
    case unknown = "unknown"

    var isPermanentForPassiveWait: Bool {
        switch self {
        case .permissionDenied, .ioError, .unsupportedTopology, .disconnected, .replaced, .timedOut:
            return true
        case .busy, .vetoed, .notMounted, .alreadyInProgress, .unknown:
            return false
        }
    }

    var isRemediationEligible: Bool {
        self == .busy || self == .vetoed
    }
}

enum StopStatus: String, Equatable, Hashable, Codable {
    case exited
    case alreadyExited
    case releasedVolume
    case stayedOpen
    case probeFailed
    case skippedIdentityChanged
    case skippedPolicyRejected
    case skippedCancelled
    case failedToDeliver
}

struct StopAttemptResult: Equatable, Hashable, Codable {
    let pid: pid_t
    let displayName: String
    let method: String
    let status: StopStatus
    let detail: String?
}

/// Identifies a specific approved running process instance so a stale UI dialog
/// can never transfer consent to a recycled PID or changed category.
struct ApprovedProcessTarget: Equatable, Hashable, Codable {
    let instanceID: ProcessInstanceID
    let displayName: String
    let category: HolderCategory
    let bundleIdentifier: String?
}

enum ApprovedAction: Equatable, Hashable, Codable {
    case quitApps(targets: [ApprovedProcessTarget])
    case closeFinderWindows
    case ejectNestedImages(images: [NestedDiskImage])
    case stopTimeMachineBackup
    case stopAnalysisServices(targets: [ApprovedProcessTarget])
    case stopCLIProcesses(targets: [ApprovedProcessTarget])
}

struct AvailableRemediation: Equatable, Codable {
    let autoStopIndexers: [Holder]
    let quitApps: [Holder]
    let closeFinderWindows: Bool
    let nestedDiskImages: [NestedDiskImage]
    let stopTimeMachineBackup: Bool
    let stopAnalysisServices: [Holder]
    let stopCLIProcesses: [Holder]
    let openSpotlightSettings: Bool
    let shellInstructions: [String]
    let protectedReasons: [String]

    var hasInteractiveAction: Bool {
        !quitApps.isEmpty
            || closeFinderWindows
            || !nestedDiskImages.isEmpty
            || stopTimeMachineBackup
            || !stopAnalysisServices.isEmpty
            || !stopCLIProcesses.isEmpty
    }
}

struct EjectReport: Equatable, Codable {
    let drive: Drive
    let stopAttempts: [StopAttemptResult]
    let nestedImagesEjected: [String]
    let timeMachineStopped: Bool
    let finderWindowsClosed: Bool
    let osReportedBusy: Bool
    /// True when a submitted Disk Arbitration request timed out before callback delivery,
    /// ensuring callers ALWAYS reconcile the attachment once teardown completes (even if
    /// teardown already finished before the caller began waiting).
    let hadPendingTimeout: Bool
    /// When a nested disk image timed out during remediation, carries that inner disk's
    /// verified `Drive` so CLI and GUI recovery target the exact attachment that timed out.
    let pendingRecoveryDrive: Drive?
    let inspection: DriveInspection?
    let availableRemediation: AvailableRemediation?
    let notes: [String]

    init(
        drive: Drive,
        stopAttempts: [StopAttemptResult],
        nestedImagesEjected: [String],
        timeMachineStopped: Bool,
        finderWindowsClosed: Bool,
        osReportedBusy: Bool = false,
        hadPendingTimeout: Bool = false,
        pendingRecoveryDrive: Drive? = nil,
        inspection: DriveInspection?,
        availableRemediation: AvailableRemediation?,
        notes: [String]
    ) {
        self.drive = drive
        self.stopAttempts = stopAttempts
        self.nestedImagesEjected = nestedImagesEjected
        self.timeMachineStopped = timeMachineStopped
        self.finderWindowsClosed = finderWindowsClosed
        self.osReportedBusy = osReportedBusy
        self.hadPendingTimeout = hadPendingTimeout
        self.pendingRecoveryDrive = pendingRecoveryDrive
        self.inspection = inspection
        self.availableRemediation = availableRemediation
        self.notes = notes
    }

    var exitedNames: [String] {
        stopAttempts
            .filter { $0.status == .exited }
            .map(\.displayName)
    }

    var releasedNames: [String] {
        stopAttempts
            .filter { $0.status == .releasedVolume || $0.status == .alreadyExited }
            .map(\.displayName)
    }

    var stoppedNames: [String] {
        exitedNames
    }

    var stayedOpenNames: [String] {
        stopAttempts
            .filter { $0.status == .stayedOpen }
            .map(\.displayName)
    }
}

enum EjectOutcome: Equatable, Codable {
    case ejected(EjectReport)
    case dryRunClear(EjectReport)
    case dryRunUncertain(EjectReport)
    case disconnected(EjectReport)
    case replaced(EjectReport)
    case blocked(EjectFailureClass, String, EjectReport)
    case unmountedButEjectFailed(EjectFailureClass, String, EjectReport)
    case failed(EjectFailureClass, String, EjectReport)
    case timedOut(EjectReport)
    case cancelled(EjectReport)

    var exitCode: ExitCode {
        switch self {
        case .ejected, .dryRunClear:
            return .success
        case .blocked, .dryRunUncertain:
            return .blocked
        case .disconnected, .replaced:
            return .disconnected
        case .unmountedButEjectFailed:
            return .unmountedButEjectFailed
        case .timedOut:
            return .timedOut
        case .failed, .cancelled:
            return .failed
        }
    }
}

struct EjectOptions: Equatable {
    var autoStopSafeIndexers: Bool = true
    var quitApps: Bool = false
    var stopAnalysisServices: Bool = false
    var stopCLIProcesses: Bool = false
    var ejectNestedImages: Bool = false
    var stopTimeMachineBackup: Bool = false
    var closeFinderWindows: Bool = false
    var dryRun: Bool = false
    var appQuitTimeout: TimeInterval = 20.0
    var serviceStopTimeout: TimeInterval = 5.0
    var backupStopTimeout: TimeInterval = 30.0
}

enum EjectProgress: Equatable {
    case checkingDrive
    case ejecting
    case scanningHolders
    case stopping(String)
    case waiting(String)
    case inFlightEject
}

/// Pure, unit-testable Quit guard evaluator based directly on the current Apple Event's
/// `kAEQuitReason` (`'why?'`) **parameter** from macOS — never a wall-clock notification window —
/// so a canceled logout can NEVER disable the Quit guard for a subsequent manual Quit.
enum QuitGuardPolicy {
    // Four-character OSType codes from <CoreServices/AE/AERegistry.h>:
    // kAEQuitReason = 'why?' (0x7768793F) — delivered as a parameter descriptor (`paramDescriptor`).
    static let quitReasonKeyword: AEKeyword = 0x7768_793F
    static let systemShutdownReasons: Set<OSType> = [
        0x6C6F_676F, // 'logo' kAELogOut
        0x726C_676F, // 'rlgo' kAEReallyLogOut
        0x7272_7374, // 'rrst' kAEShowRestartDialog
        0x7265_7374, // 'rest' kAERestart
        0x7273_646E, // 'rsdn' kAEShowShutdownDialog
        0x7368_7574, // 'shut' kAEShutDown
    ]

    static func quitReason(from event: NSAppleEventDescriptor?) -> OSType? {
        // Check both attribute and parameter slots so macOS logout/shutdown events are detected
        // accurately regardless of which descriptor slot loginwindow populates.
        event?.attributeDescriptor(forKeyword: quitReasonKeyword)?.typeCodeValue
            ?? event?.paramDescriptor(forKeyword: quitReasonKeyword)?.typeCodeValue
    }

    static func isSystemLogoutOrShutdown(event: NSAppleEventDescriptor?) -> Bool {
        isSystemLogoutOrShutdown(quitReason: quitReason(from: event))
    }

    static func isSystemLogoutOrShutdown(quitReason: OSType?) -> Bool {
        guard let reason = quitReason else { return false }
        return systemShutdownReasons.contains(reason)
    }
}
