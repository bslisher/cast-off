#!/bin/bash
# Builds CastOff and installs it into ~/Applications.
# Options:
#   --build-only   Compile into build/CastOff.app without installing or launching.
#   --no-open      Install without launching the menu bar app.
#   --universal    Build a universal binary (arm64 + x86_64) via lipo.
#   --test         Run deterministic unit tests (Tests/run-unit-tests.sh).
#   --dmg          Build build/CastOff-<version>.dmg + SHA-256 checksum (implies --build-only).
# Set INSTALL_DIR to install somewhere else.

set -euo pipefail
cd "$(dirname "$0")"

BUILD_ONLY=0
NO_OPEN=0
UNIVERSAL=0
RUN_TESTS=0
MAKE_DMG=0

for arg in "$@"; do
    case "$arg" in
        --build-only) BUILD_ONLY=1 ;;
        --no-open) NO_OPEN=1 ;;
        --universal) UNIVERSAL=1 ;;
        --test) RUN_TESTS=1 ;;
        --dmg)
            MAKE_DMG=1
            BUILD_ONLY=1
            ;;
        -h|--help)
            echo "Usage: ./build.sh [--build-only] [--no-open] [--universal] [--test] [--dmg]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 64
            ;;
    esac
done

command -v swiftc >/dev/null || { echo "swiftc not found. Install Xcode or run: xcode-select --install" >&2; exit 1; }

if [ "$RUN_TESTS" -eq 1 ]; then
    echo "Running unit tests..."
    bash Tests/run-unit-tests.sh
fi

INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"
if [ "$BUILD_ONLY" -eq 1 ]; then
    BUILT="build/CastOff.app"
    rm -rf "$BUILT"
    mkdir -p build
else
    # Stage ON the destination filesystem (`$INSTALL_DIR`) so the final swap uses
    # same-filesystem POSIX `renamex_np` / `os.rename` rather than a cross-volume copy.
    mkdir -p "$INSTALL_DIR"
    STAGE_DIR="$(mktemp -d "$INSTALL_DIR/.castoff-stage.XXXXXX")"
    trap 'rm -rf "$STAGE_DIR"' EXIT
    BUILT="$STAGE_DIR/CastOff.app"
fi

mkdir -p "$BUILT/Contents/MacOS" "$BUILT/Contents/Resources"
cp Resources/Info.plist "$BUILT/Contents/Info.plist"

# Build AppIcon.icns from Resources/make-icon.swift if missing or stale.
ICNS="Resources/AppIcon.icns"
if [ ! -f "$ICNS" ] || [ Resources/make-icon.swift -nt "$ICNS" ]; then
    echo "Generating AppIcon.icns..."
    ICON_WORK="$(mktemp -d)"
    ICONSET="$ICON_WORK/AppIcon.iconset"
    mkdir -p "$ICONSET"
    swift Resources/make-icon.swift "$ICON_WORK/icon-1024.png"
    for s in 16 32 128 256 512; do
        sips -z "$s" "$s" "$ICON_WORK/icon-1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        sips -z "$((s * 2))" "$((s * 2))" "$ICON_WORK/icon-1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$ICNS"
    rm -rf "$ICON_WORK"
fi
cp "$ICNS" "$BUILT/Contents/Resources/AppIcon.icns"

SWIFT_FRAMEWORKS=(
    -framework AppKit
    -framework DiskArbitration
    -framework IOKit
    -framework Security
    -framework ServiceManagement
    -framework UserNotifications
)

if [ "$UNIVERSAL" -eq 1 ]; then
    echo "Compiling universal binary (arm64 + x86_64)..."
    BIN_WORK="$(mktemp -d)"
    swiftc -O -swift-version 5 \
        -target "arm64-apple-macos13.0" \
        "${SWIFT_FRAMEWORKS[@]}" \
        Sources/*.swift \
        -o "$BIN_WORK/CastOff-arm64"
    swiftc -O -swift-version 5 \
        -target "x86_64-apple-macos13.0" \
        "${SWIFT_FRAMEWORKS[@]}" \
        Sources/*.swift \
        -o "$BIN_WORK/CastOff-x86_64"
    lipo -create "$BIN_WORK/CastOff-arm64" "$BIN_WORK/CastOff-x86_64" -output "$BUILT/Contents/MacOS/CastOff"
    rm -rf "$BIN_WORK"
else
    echo "Compiling ($(uname -m))..."
    swiftc -O -swift-version 5 \
        -target "$(uname -m)-apple-macos13.0" \
        "${SWIFT_FRAMEWORKS[@]}" \
        Sources/*.swift \
        -o "$BUILT/Contents/MacOS/CastOff"
fi

codesign --force --sign - "$BUILT"

# Smoke-verify the freshly built binary before touching any existing installation.
"$BUILT/Contents/MacOS/CastOff" --version >/dev/null

if [ "$MAKE_DMG" -eq 1 ]; then
    VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)"
    DMG_PATH="build/CastOff-${VERSION}.dmg"
    DMG_STAGE="$(mktemp -d)"
    cp -R "$BUILT" "$DMG_STAGE/CastOff.app"
    ln -s /Applications "$DMG_STAGE/Applications"
    rm -f "$DMG_PATH" "${DMG_PATH}.sha256"
    echo "Creating $DMG_PATH..."
    hdiutil create -quiet -volname "Cast Off ${VERSION}" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"
    rm -rf "$DMG_STAGE"
    shasum -a 256 "$DMG_PATH" > "${DMG_PATH}.sha256"
    echo "Packaged $PWD/$DMG_PATH"
    cat "${DMG_PATH}.sha256"
    exit 0
fi

if [ "$BUILD_ONLY" -eq 1 ]; then
    echo "Built $PWD/$BUILT"
    exit 0
fi

TARGET="$INSTALL_DIR/CastOff.app"

# Atomic, operation-gated upgrade:
# Holds an EXCLUSIVE flock on `_operation_gate.lock` continuously across:
#   1. Rejecting running pre-0.2.0 bundles (which lacked lock-gate support; user must quit manually)
#   2. Verifying no active eject operations (shared gate lock or per-disk locks) or CLI runs exist
#   3. Cleanly quitting any idle GUI instance at the literal `$TARGET/Contents/MacOS/CastOff` path
#   4. Single-syscall atomic swap (`renamex_np` with `RENAME_SWAP`) on the destination filesystem
# Because `LOCK_EX` on `_operation_gate.lock` is held through the swap, no new eject can start
# in the gap between checking locks, quitting the app, and replacing the bundle.
python3 - "$BUILT" "$TARGET" <<'PY'
import ctypes, fcntl, glob, os, plistlib, re, signal, subprocess, sys, time

built, target = sys.argv[1], sys.argv[2]
target_exe = os.path.join(target, "Contents", "MacOS", "CastOff")
lock_dir = os.path.expanduser("~/Library/Caches/io.github.bslisher.CastOff/locks")
os.makedirs(lock_dir, exist_ok=True)
gate_path = os.path.join(lock_dir, "_operation_gate.lock")

def parse_semver_core(raw):
    if not raw or not isinstance(raw, str):
        return (0, 0, 0)
    core = raw.strip().split("-", 1)[0].split("+", 1)[0]
    nums = []
    for part in core.split("."):
        m = re.match(r"^(\d+)", part)
        if m:
            nums.append(int(m.group(1)))
    while len(nums) < 3:
        nums.append(0)
    return tuple(nums[:3])

gate_fd = os.open(gate_path, os.O_CREAT | os.O_RDWR, 0o600)
try:
    try:
        fcntl.flock(gate_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.stderr.write("Error: CastOff currently has an active eject operation in progress; wait for it to finish and retry.\n")
        sys.exit(1)

    # Also verify no legacy per-disk lock is held.
    for lock_path in glob.glob(os.path.join(lock_dir, "*.lock")):
        if os.path.abspath(lock_path) == os.path.abspath(gate_path):
            continue
        try:
            fd = os.open(lock_path, os.O_RDWR)
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
            except BlockingIOError:
                sys.stderr.write(f"Error: CastOff has an active eject lock ({os.path.basename(lock_path)}); wait for it to finish and retry.\n")
                sys.exit(1)
            finally:
                os.close(fd)
        except OSError:
            pass

    if os.path.exists(target_exe):
        real_target_exe = os.path.realpath(target_exe)
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        PROC_PIDPATHINFO_MAXSIZE = 4096

        def proc_path(pid):
            buf = ctypes.create_string_buffer(PROC_PIDPATHINFO_MAXSIZE)
            n = libproc.proc_pidpath(ctypes.c_int(pid), buf, ctypes.c_uint32(PROC_PIDPATHINFO_MAXSIZE))
            return os.path.realpath(buf.value.decode("utf-8", "replace")) if n > 0 else None

        def matching_instances():
            out = subprocess.check_output(["ps", "-axo", "pid=,args="], text=True)
            gui_pids, cli_pids = [], []
            for line in out.splitlines():
                parts = line.strip().split(None, 1)
                if not parts or not parts[0].isdigit():
                    continue
                pid = int(parts[0])
                if pid == os.getpid():
                    continue
                if proc_path(pid) != real_target_exe:
                    continue
                args = parts[1] if len(parts) > 1 else ""
                if " --" in args:
                    cli_pids.append(pid)
                else:
                    gui_pids.append(pid)
            return gui_pids, cli_pids

        gui_pids, cli_pids = matching_instances()
        if cli_pids:
            sys.stderr.write(f"Error: active CastOff CLI invocation(s) at {real_target_exe} (PIDs {cli_pids}); aborting install.\n")
            sys.exit(1)

        if gui_pids:
            # Check installed version: pre-0.2.0 versions do not participate in `_operation_gate.lock`.
            installed_ver = None
            plist_path = os.path.join(target, "Contents", "Info.plist")
            if os.path.isfile(plist_path):
                try:
                    with open(plist_path, "rb") as f:
                        installed_ver = plistlib.load(f).get("CFBundleShortVersionString")
                except Exception:
                    installed_ver = None
            if parse_semver_core(installed_ver) < (0, 2, 0):
                sys.stderr.write(f"Error: an older CastOff ({installed_ver or 'unknown'}) is running at {target}. Please quit it from the menu bar before upgrading.\n")
                sys.exit(1)

            for pid in gui_pids:
                if proc_path(pid) == real_target_exe:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass

            deadline = time.monotonic() + 5.0
            while time.monotonic() < deadline:
                rem_gui, _ = matching_instances()
                if not rem_gui:
                    break
                time.sleep(0.2)

            rem_gui, _ = matching_instances()
            if rem_gui:
                sys.stderr.write(f"Error: existing CastOff instance at {real_target_exe} (PIDs {rem_gui}) did not quit cleanly; aborting install.\n")
                sys.exit(1)

    # Single-syscall atomic replacement via macOS `renamex_np(..., RENAME_SWAP)` while holding
    # `_operation_gate.lock` exclusively. Removes the live missing-path window on upgrade and
    # leaves the existing bundle untouched if the syscall fails or is unsupported.
    had_target = os.path.isdir(target)
    try:
        if os.environ.get("CASTOFF_TEST_INJECT_SWAP_FAIL") == "1":
            raise OSError("Injected swap failure for atomic-preservation test")
        if had_target:
            libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
            RENAME_SWAP = 0x00000002
            rc = libc.renamex_np(built.encode("utf-8"), target.encode("utf-8"), ctypes.c_uint(RENAME_SWAP))
            if rc != 0:
                err = ctypes.get_errno()
                raise OSError(err, f"renamex_np(RENAME_SWAP) failed: {os.strerror(err)}")
            # After RENAME_SWAP, `built` now refers to the old bundle inside $STAGE_DIR and will be
            # cleaned up by the shell EXIT trap.
        else:
            os.rename(built, target)
    except Exception as exc:
        sys.stderr.write(f"Error installing {target}: {exc}\n")
        sys.exit(1)
finally:
    try:
        fcntl.flock(gate_fd, fcntl.LOCK_UN)
    finally:
        os.close(gate_fd)
PY

if [ "$NO_OPEN" -eq 0 ]; then
    open "$TARGET"
    echo "Installed $TARGET. Look for the eject icon in your menu bar."
else
    echo "Installed $TARGET."
fi
