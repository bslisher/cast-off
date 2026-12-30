# Cast Off

A free menu bar app for Mac drives that won't let go.

**Website:** https://bslisher.github.io/cast-off/

Sometimes macOS refuses to eject an external drive even though you've closed everything. Background indexing and thumbnail services, open apps, mounted disk images, Finder windows, Time Machine backups, or a terminal sitting inside the volume can all keep a drive busy.

Cast Off diagnoses what is holding your drive and helps you end those jobs **nicely** — without ever force-ejecting or sending `SIGKILL`.

## Safety guarantees

- **Never force-ejects and never sends `SIGKILL` or `forceTerminate()` to user apps or system processes.** (Cast Off only escalates termination against its own timed-out helper subprocesses such as `lsof` or `tmutil`.)
- **Authoritative "Safe to unplug"**: Cast Off only reports a drive as safe to unplug when macOS Disk Arbitration confirms both whole-disk unmount and physical eject succeeded on the verified `DADisk` handle for the originally selected medium. If unmount succeeds but physical eject fails, the menu offers **Retry Physical Eject** for that verified attachment instead of claiming success.
- **Attachment-bound identity (fail-closed)**: Drives and nested disk images require per-attachment/per-medium anchors (media UUID, volume UUIDs, or Disk Arbitration appearance time — never a bare `diskN` or reusable port path alone). Every target volume, container, and physical disk is re-verified immediately before Disk Arbitration submission. (Note: Apple's `diskarbitrationd` IPC resolves disk IDs upon daemon receipt, so a narrow residual kernel-IPC window remains.)
- **Instance-bound process approvals**: Interactive approvals bind to each process's verified `ProcessInstanceID` (PID + kernel start time + executable path, plus bundle ID for apps). Before any `SIGTERM`, Cast Off re-probes open handles and access modes across every volume on the drive, arms `kqueue` (`EVFILT_PROC`/`NOTE_EXIT`), re-verifies identity, and runs a zero-timeout `kevent` check immediately prior to signaling. (Note: macOS has no public `pidfd_send_signal`; this minimizes the POSIX PID window to microseconds.)
- **No root execution**: Cast Off refuses to run as root (`geteuid() == 0`) so it cannot accidentally signal system daemons.
- **Multi-store protection**: Multi-disk APFS/RAID containers are detected via IOKit across all participating stores and rejected rather than partially ejected.

## What happens when you click Eject

1. Cast Off tries a normal two-phase whole-disk unmount and eject via Disk Arbitration.
2. If macOS rejects unmount because the drive is **busy** (never on I/O or permission errors), Cast Off gathers read-only evidence from:
   - NUL-delimited `lsof` open-file, `cwd`, `mmap`, and read/write handle records for your user's processes,
   - `libproc`, `sysctl`, `Security.framework` (`anchor apple`), and `NSRunningApplication`,
   - `hdiutil info -plist` (nested disk images mounted from files on the drive), and
   - `tmutil` (active Time Machine backup status and configured destinations).
   *(Note: Non-root `lsof` cannot see processes owned by `root` or system users like `_mds_stores`. When macOS reports busy with zero user-visible holders, Cast Off explains that a macOS system service such as Spotlight indexing or a kernel handle may be holding the drive and offers **Eject When Free** plus a **Spotlight Settings…** shortcut.)*
3. If **only** strictly verified, affirmatively non-writing, Apple-signed stateless indexers/thumbnailers hold the drive, Cast Off re-probes open handles across every mounted volume on the drive, re-verifies drive attachment and each process's PID start time, executable path, and code signature, arms a `kqueue` exit watch, sends a single graceful `SIGTERM`, waits for exit, and runs a short bounded normal eject retry (up to 3 settle attempts, never re-signaling relaunched workers).
4. If anything else is holding the drive, nothing is stopped automatically. Cast Off opens a clear dialog showing every holder, whether it has files open for writing, and safe cooperative options you can approve:
   - **Open apps**: Graceful standard Quit (`NSRunningApplication.terminate()`, the same as `⌘Q`). Unsaved-document Save prompts appear normally and can be cancelled without losing data.
   - **Nested disk images**: Normal non-force eject of the verified mounted `.dmg`/`.sparsebundle` first, then the outer drive.
   - **Time Machine**: Optional user-confirmed stop via `tmutil stopbackup` (unchecked by default; explicitly discloses that macOS's `tmutil stopbackup` is global and cancels whichever backup session is currently active, after Cast Off confirms this drive is the active destination).
   - **Finder windows**: Close Finder windows pointing at the drive via AppleScript (never kills or restarts Finder, and refused if a fresh scan is incomplete, a Finder copy is active, or Finder holds write/unverified handles).
   - **Apple background & Photos library services** (`photoanalysisd`, `mediaanalysisd`, `QuickLookUIService`, `photolibraryd`, `cloudphotod`, and other user-owned Apple extensions such as `Siri AI`): Optional user-confirmed graceful `SIGTERM` (unchecked by default, with a one-click **Select all** toggle when multiple services are present). Stopped in **consumer-first order** (read-only readers → analysis/extensions → `cloudphotod` → `photolibraryd` last right before unmount) so coupled XPC consumers do not respawn `photolibraryd` mid-eject.
   - **User CLI jobs**: Optional user-confirmed graceful `SIGTERM` (unchecked by default; writing processes are flagged with a warning).
   - **Eject When Free**: Pure passive wait with backoff. Never signals processes while waiting, periodically attempts a normal non-force OS eject (handling non-blocking `O_EVTONLY` watchers), and stops immediately on disconnect, replacement, or permanent non-busy errors.

## Verified automatic stop list

Cast Off only auto-stops a process when **all** of these hold: owned by the current non-root user, signed by Apple (`anchor apple`), read-only handles only on the drive, verified PID instance start time, and exact executable path under `/System/Library/` or `/System/Applications/`:

- `mdworker`, `mdworker_shared`, `corespotlightd`, `managedcorespotlightd`
- `QuickLookSatellite`, `com.apple.quicklook.ThumbnailsAgent`, `quicklookd`
- `iconservicesagent`
- `searchtoold`, `WallpaperImageExtension`, `PhotosReliveWidget`

Processes with spoofed names (or Simulator runtime copies under `/private/var/run/com.apple.security.cryptexd/`) are rejected.

## What Cast Off always leaves alone

- **Shells** (`zsh`, `bash`, `sh`, `fish`, etc.) with their current directory on the drive — Cast Off shows the exact folder and tells you to `cd ~` in that terminal.
- **Active Finder copies** (`DesktopServicesHelper`).
- **Core macOS filesystem daemons** (`fseventsd`, `revisiond`).
- **Spotlight system daemons** (`mds` running as `root`, `mds_stores` running as `_mds_stores`) — non-root `lsof` cannot observe them; when a drive is busy with no user-visible holders, Cast Off explains that a system service such as Spotlight may be holding the drive, offers **Eject When Free**, and provides a shortcut to Spotlight Privacy Settings.
- **Processes owned by root or other users.**

## Build & release

You need macOS 13 or later and Xcode or its Command Line Tools.

```sh
git clone https://github.com/bslisher/cast-off.git
cd cast-off
./build.sh
```

`./build.sh` generates `AppIcon.icns`, compiles, ad-hoc signs, smoke-verifies `--version`, performs an atomic lock-gated install into `~/Applications/CastOff.app`, and opens it.

Build options:
- `./build.sh --build-only` — Build into `build/CastOff.app` without installing or launching.
- `./build.sh --no-open` — Install without launching the menu bar app.
- `./build.sh --universal` — Build a universal binary (`arm64` + `x86_64`) via `lipo`.
- `./build.sh --test` — Run `./Tests/run-unit-tests.sh` before building.
- `./build.sh --universal --test --dmg` — Run unit tests, build a universal `.app`, and package `build/CastOff-<version>.dmg` + `.sha256` checksum (without touching `~/Applications`).

See [CHANGELOG.md](CHANGELOG.md) for release notes (currently `1.0.0-rc1`).

## Command line

```sh
BIN=~/Applications/CastOff.app/Contents/MacOS/CastOff

$BIN --help                                    # Usage and exit codes
$BIN --list [--json]                           # Show drives and inspected holders
$BIN --inspect [--] "My Drive" [--json]        # Inspect one drive without changing anything
$BIN --eject [--] "My Drive" [--dry-run]       # Normal eject (+ single verified indexer stop)
$BIN --eject "My Drive" --quit-apps            # Also gracefully quit GUI apps holding the drive
$BIN --eject "My Drive" --eject-nested-images  # Eject nested disk images first
$BIN --eject "My Drive" --stop-backup          # Stop an active Time Machine backup cleanly
$BIN --eject "My Drive" --stop-apple-services  # Also stop Apple background & Photos services (alias: --stop-analysis)
$BIN --eject "My Drive" --stop-cli             # Also stop user non-shell CLI jobs (SIGTERM)
$BIN --eject "My Drive" --close-finder         # Close Finder windows showing the drive
$BIN --eject "My Drive" --wait --timeout 120   # Passive wait until free (bounded)
$BIN --login on|off|status                     # Manage Start at Login
```

Targets may be a unique volume name, exact mount path (`/Volumes/My Drive`), or physical disk ID (`disk4`). Ambiguous volume names are rejected with exit code `64`. While a macOS Disk Arbitration request is pending after a timeout, the CLI keeps holding its locks cooperatively (even across `SIGTERM`) until macOS finishes; only an uncatchable `SIGKILL` or an explicit `SIGINT` (Ctrl+C) releases locks early with a warning.

## Tests

- `./Tests/run-unit-tests.sh` — Fast, deterministic Swift unit tests for all parsers, error classification, safety invariants, PID/disk reuse, spoof rejection, cancelled saves, and cancellation.
- `./Tests/disk-image-tests.sh` — Hardened integration tests against uniquely named, ownership-verified throwaway disk images (testing real AppKit GUI apps, cancelled Quit, nested DMGs, shell `cwd`, stubborn `SIGTERM`-ignoring processes, spoofed `mdworker` rejection, multi-volume disks, and passive `--wait`/`--timeout`).

## License

Cast Off's source code is licensed under the [MIT License](LICENSE). The bundled Fraunces web font in `docs/fonts/` is licensed separately under the [SIL Open Font License 1.1](docs/fonts/OFL.txt).
