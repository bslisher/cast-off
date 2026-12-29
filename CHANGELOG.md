# Changelog

All notable changes to Cast Off are documented here.

## 1.0.0-rc1 — Release Candidate 1

### UI, Menu Bar & Apple HIG
- Added a native macOS app icon (`Resources/make-icon.swift` → `Resources/AppIcon.icns`) matching Cast Off's nautical palette so alerts, notifications, `~/Applications`, and Login Items show a crisp icon.
- Added media-aware SF Symbols per drive (`externaldrive.fill` for USB/Thunderbolt drives, `sdcard.fill` for SD cards, `opticaldiscdrive.fill` for disk images, and `externaldrive.fill.badge.exclamationmark` for multi-store containers).
- Added live free-space / capacity & connection protocol subtitles on macOS 14.4+ (and rich tooltips on macOS 13+), computed off the main thread without affecting volume identity checks.
- Switched menu bar icon to a warning badge with clear tooltip when an unmounted drive is awaiting **Retry Physical Eject**, and updated dynamic tooltips to reflect connected drive count.
- Added **Open in Finder**, **Copy Mount Path**, and **Open Disk Utility…** to each drive's options submenu.
- Added **Copy Activity Log** and **Clear Recent Activity** to the **Recent Activity** submenu, plus an **About Cast Off…** dialog with version info and links.
- Improved empty-state menu presentation (**No External Drives Connected**).

### Engineering & CLI Reliability
- Made `AppInfo.version` read `CFBundleShortVersionString` from `Info.plist` so `--version`, About dialog, and bundle metadata stay in sync.
- Added `--` end-of-options support for `--eject` and `--inspect` so volume names beginning with `-` work cleanly from Terminal.
- Hardened Finder window path matching in AppleScript to normalize trailing slashes before prefix checks.
- Included volume storage capacity summaries in `--list` and `--inspect` output (and optional fields in `--json`).
- Fixed pre-release semver comparison in `build.sh`'s atomic upgrader (handling suffixes like `-rc1` cleanly).

### Build, Packaging & Tests
- Added `--universal` (arm64 + x86_64 via `lipo`), `--test` (runs unit tests), and `--dmg` (packages `build/CastOff-<version>.dmg` + `.sha256` checksum) to `build.sh`.
- Expanded deterministic Swift unit tests to 212 checks covering Unicode/space/colon `lsof` records, hyphen-prefixed volume names, capacity-invariant `Volume` equality, v0.2.0 persisted JSON compatibility, media icons/subtitles, shared APFS container sizing, and login-shell classification.

## 0.2.0

- Replaced `diskutil` shelling and name-only process matching with an in-process Disk Arbitration + IOKit backend (`DADiskUnmount` + `DADiskEject`).
- Added attachment-bound identity verification, multi-store APFS/RAID protection, queue-serialized Disk Arbitration timeout lock ownership, and generation-tracked crash-safe `RecoveryTracker`.
- Added interactive cooperative remediation (graceful GUI app Quit preserving Save prompts, nested disk images, verified Time Machine `stopbackup`, Finder window closing, verified Apple-signed read-only indexer auto-stop with `SecCodeCheckValidity` + `kqueue`, and passive `--wait`).
- Added structured CLI (`--list`, `--inspect`, `--eject`, `--json`, `--dry-run`, `--eject-only`, `--expect-identity`), 185 deterministic unit tests, and hardened disk-image integration tests.

## 0.1.0

- Initial menu bar release with basic `diskutil` eject, Spotlight/Photos indexer stop list, and passive waiting.
