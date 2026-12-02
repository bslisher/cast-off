#!/bin/bash
# Safe integration test suite for Cast Off using uniquely named throwaway disk images.
#
# Safety guarantees:
# - Unique per-run token prevents collisions with real drives or other runs.
# - Captures exact attached BSD devices from `hdiutil attach -plist`.
# - Verifies image ownership under $WORK via `hdiutil info -plist` before every write,
#   partition, or cleanup detach.
# - Never uses wildcard globs or `-force` cleanup.
# - Note: Test 13 briefly acquires a shared lock on ~/Library/Caches/io.github.bslisher.CastOff/locks/_operation_gate.lock
#   to verify upgrade gating; avoid running a live Cast Off eject concurrently during Test 13.
#
# Usage: Tests/disk-image-tests.sh [path to CastOff binary]

set -uo pipefail

BIN="${1:-$(cd "$(dirname "$0")/.." && pwd)/build/CastOff.app/Contents/MacOS/CastOff}"
if [ ! -x "$BIN" ]; then
    BIN="$HOME/Applications/CastOff.app/Contents/MacOS/CastOff"
fi
if [ ! -x "$BIN" ]; then
    echo "CastOff binary not found. Run ./build.sh --build-only first." >&2
    exit 1
fi

RUN_ID="$$_$(date +%s)"
WORK="$(mktemp -d "/tmp/castoff-test-${RUN_ID}.XXXXXX")"
PASS=0
FAIL=0
# Compile a tiny SDK-backed helper using named `struct proc_bsdinfo` fields from <libproc.h>
# so helper PID tracking has exact microsecond kernel start-time precision on arm64 and x86_64.
cc -x c -o "$WORK/proc_stamp" - <<'SOURCE'
#include <libproc.h>
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
    if (argc != 2) return 2;
    pid_t pid = (pid_t)atoi(argv[1]);
    struct proc_bsdinfo info;
    int r = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, (int)sizeof(info));
    if (r != (int)sizeof(info)) return 1;
    printf("%llu.%llu\n", (unsigned long long)info.pbi_start_tvsec, (unsigned long long)info.pbi_start_tvusec);
    return 0;
}
SOURCE

HOLDER_RECORDS=()
ATTACHED_DEVS=()
OWNED_MOUNTS=()

proc_start_stamp() {
    "$WORK/proc_stamp" "$1" 2>/dev/null || true
}

register_holder() {
    local pid="$1"
    local started
    started="$(proc_start_stamp "$pid")"
    if [ -n "$started" ]; then
        HOLDER_RECORDS+=("${pid}|${started}")
    fi
}

retire_holder() {
    local target_pid="$1"
    local next=()
    for rec in "${HOLDER_RECORDS[@]:-}"; do
        [ -z "$rec" ] && continue
        local rpid="${rec%%|*}"
        if [ "$rpid" != "$target_pid" ]; then
            next+=("$rec")
        fi
    done
    HOLDER_RECORDS=("${next[@]:-}")
}

safe_kill_verified() {
    local sig="$1" pid="$2" expected_start="$3"
    local current_start
    current_start="$(proc_start_stamp "$pid")"
    if [ -n "$current_start" ] && [ "$current_start" = "$expected_start" ]; then
        kill "-$sig" "$pid" 2>/dev/null || true
    fi
}

is_owned_dev() {
    local dev="$1"
    python3 - "$dev" "$WORK" "${OWNED_MOUNTS[@]:-}" <<'PY'
import plistlib, subprocess, sys
dev, work = sys.argv[1], sys.argv[2]
owned_roots = [work + "/"] + [m + "/" for m in sys.argv[3:] if m]
try:
    raw = subprocess.check_output(["hdiutil", "info", "-plist"])
    info = plistlib.loads(raw)
except Exception:
    sys.exit(2) # Inconclusive probe error!
for img in info.get("images", []):
    path = img.get("image-path", "")
    if not any(path.startswith(root) for root in owned_roots):
        continue
    for ent in img.get("system-entities", []):
        entry = ent.get("dev-entry", "")
        if entry == dev or entry.startswith(dev + "s"):
            sys.exit(0)
sys.exit(1) # Confirmed not attached / not owned
PY
}

is_detached_dev() {
    local dev="$1"
    python3 - "$dev" <<'PY'
import plistlib, subprocess, sys
dev = sys.argv[1]
raw = subprocess.check_output(["hdiutil", "info", "-plist"])
info = plistlib.loads(raw)
for img in info.get("images", []):
    for ent in img.get("system-entities", []):
        entry = ent.get("dev-entry", "")
        if entry == dev or entry.startswith(dev + "s"):
            sys.exit(1) # Still attached!
sys.exit(0) # Physically detached
PY
}

cleanup() {
    # Gracefully stop ONLY live, unretired helper processes matching their recorded start time.
    for rec in "${HOLDER_RECORDS[@]:-}"; do
        [ -z "$rec" ] && continue
        local pid="${rec%%|*}"
        local started="${rec#*|}"
        safe_kill_verified TERM "$pid" "$started"
    done
    sleep 0.5
    local all_detached=1
    # Detach ONLY tracked devices verified to be backed by files inside $WORK or our tracked mounts (reverse order for nested DMGs).
    for ((i=${#ATTACHED_DEVS[@]}-1; i>=0; i--)); do
        local dev="${ATTACHED_DEVS[$i]}"
        [ -z "$dev" ] && continue
        is_owned_dev "$dev"
        local rc=$?
        if [ "$rc" -eq 0 ]; then
            if ! hdiutil detach -quiet "$dev" 2>/dev/null; then
                all_detached=0
                echo "WARNING: could not cleanly detach $dev; preserving $WORK" >&2
            fi
        elif [ "$rc" -eq 2 ]; then
            all_detached=0
            echo "WARNING: hdiutil ownership probe inconclusive for $dev; preserving $WORK" >&2
        fi
    done
    if [ "$all_detached" -eq 1 ]; then
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

check_eq() {
    local name="$1" expected="$2" actual="$3"
    if [ "$actual" = "$expected" ]; then
        echo "ok    $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL  $name: expected '$expected', got '$actual'"
        FAIL=$((FAIL + 1))
    fi
}

check_contains() {
    local name="$1" needle="$2" haystack="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "ok    $name"
        PASS=$((PASS + 1))
    else
        echo "FAIL  $name: expected substring '$needle', got '$haystack'"
        FAIL=$((FAIL + 1))
    fi
}

wait_until() {
    local deadline=$(($(date +%s) + $1))
    shift
    while [ "$(date +%s)" -le "$deadline" ]; do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 0.2
    done
    return 1
}

extract_whole_dev() {
    python3 -c '
import plistlib, re, sys
d = plistlib.loads(sys.stdin.buffer.read())
for e in d.get("system-entities", []):
    dev = e.get("dev-entry", "")
    if re.fullmatch(r"/dev/disk[0-9]+", dev):
        print(dev)
        sys.exit(0)
# Fallback: strip partition suffix
first = d["system-entities"][0]["dev-entry"]
print(re.sub(r"s[0-9]+$", "", first))
'
}

is_mounted_path() {
    mount | grep -Fq " on $1 ("
}

LAST_DEV=""
LAST_MNT=""
attach_apfs() {
    local label="$1"
    local size="${2:-30m}"
    local vol="CO_${RUN_ID}_${label}"
    local dmg="$WORK/${vol}.dmg"
    hdiutil create -quiet -size "$size" -fs APFS -volname "$vol" "$dmg" || { echo "FATAL: hdiutil create failed" >&2; exit 1; }
    local plist
    plist="$(hdiutil attach -plist -nobrowse "$dmg")" || { echo "FATAL: hdiutil attach failed" >&2; exit 1; }
    LAST_DEV="$(printf '%s' "$plist" | extract_whole_dev)"
    LAST_MNT="$(printf '%s' "$plist" | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); print(next(e["mount-point"] for e in d["system-entities"] if "mount-point" in e))')"
    ATTACHED_DEVS+=("$LAST_DEV")
    OWNED_MOUNTS+=("$LAST_MNT")
    if ! is_owned_dev "$LAST_DEV"; then
        echo "FATAL: ownership verification failed for $LAST_DEV" >&2
        exit 1
    fi
    wait_until 5 is_mounted_path "$LAST_MNT" || { echo "FATAL: mount did not appear at $LAST_MNT" >&2; exit 1; }
    printf 'held\n' > "$LAST_MNT/held.txt"
}

echo "=== 1. CLI contract & error codes ==="
"$BIN" --help >/dev/null
check_eq "--help exits 0" "0" "$?"
"$BIN" --version >/dev/null
check_eq "--version exits 0" "0" "$?"
"$BIN" --bogus-flag 2>/dev/null
check_eq "unknown flag exits 64" "64" "$?"
# Closed stderr pipe MUST NOT kill CastOff with SIGPIPE (141)!
python3 - "$BIN" <<'PY'
import os, subprocess, sys
r, w = os.pipe()
os.close(r) # Close read end so writing to stderr triggers EPIPE/SIGPIPE
p = subprocess.run([sys.argv[1], "--bogus-flag"], stdout=subprocess.DEVNULL, stderr=w)
os.close(w)
sys.exit(0 if p.returncode == 64 else 1)
PY
check_eq "closed stderr pipe exits 64 cleanly (no SIGPIPE crash)" "0" "$?"
"$BIN" --login invalid 2>/dev/null
check_eq "invalid --login exits 64" "64" "$?"
"$BIN" --eject NonExistent --timeout 5 2>/dev/null
check_eq "--timeout without --wait exits 64" "64" "$?"
"$BIN" --eject NonExistent --wait --stop-cli 2>/dev/null
check_eq "--wait combined with --stop-cli exits 64" "64" "$?"
"$BIN" --eject NonExistent --eject-only 2>/dev/null
check_eq "--eject-only without --expect-identity exits 64 before disk discovery" "64" "$?"
JSON_LIST="$("$BIN" --list --json)"
printf '%s' "$JSON_LIST" | python3 -c 'import json,sys; json.load(sys.stdin)'
check_eq "--list --json emits valid JSON" "0" "$?"
printf '%s' "$JSON_LIST" | python3 -c '
import json, sys
items = json.load(sys.stdin)
for item in items:
    for v in item["drive"]["volumes"]:
        p = v["path"]
        assert "CoreSimulator" not in p and "cryptexd" not in p, f"Simulator runtime leaked: {p}"
'
check_eq "--list excludes Xcode Simulator runtimes" "0" "$?"

echo "=== 2. Free drive eject & dry-run (including JSON safety) ==="
attach_apfs "Plain"
PLAIN_VOL="$(basename "$LAST_MNT")"
PLAIN_MNT="$LAST_MNT"
OUT="$("$BIN" --eject "$PLAIN_VOL" --dry-run)"
check_eq "dry-run free drive exits 0" "0" "$?"
check_contains "dry-run reports dry run" "Dry run:" "$OUT"
check_eq "dry-run leaves drive mounted" "0" "$(is_mounted_path "$PLAIN_MNT" && echo 0 || echo 1)"

DRY_JSON="$("$BIN" --eject "$PLAIN_VOL" --dry-run --json)"
check_eq "dry-run --json exits 0" "0" "$?"
DRY_STATUS="$(printf '%s' "$DRY_JSON" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "Safe to unplug" not in (d.get("message") or ""); print(d["status"])')"
check_eq "dry-run --json status is dry_run_clear and never says Safe to unplug" "dry_run_clear" "$DRY_STATUS"
check_eq "dry-run --json leaves drive mounted" "0" "$(is_mounted_path "$PLAIN_MNT" && echo 0 || echo 1)"

PLAIN_DEV="$LAST_DEV"
OUT="$("$BIN" --eject "$PLAIN_VOL" --json)"
check_eq "free drive ejects exit 0" "0" "$?"
PLAIN_MSG="$(printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["status"]=="ejected"; assert "Safe to unplug" not in d["message"], d["message"]; print(d["message"])')"
check_eq "disk image eject JSON says Disk image detached (never Safe to unplug)" "Disk image detached." "$PLAIN_MSG"
check_eq "free drive unmounted" "1" "$(is_mounted_path "$PLAIN_MNT" && echo 0 || echo 1)"
check_eq "free drive physically detached" "0" "$(is_detached_dev "$PLAIN_DEV" && echo 0 || echo 1)"

echo "=== 3. Spoofed mdworker binary MUST be rejected ==="
attach_apfs "Spoof"
SPOOF_VOL="$(basename "$LAST_MNT")"
SPOOF_MNT="$LAST_MNT"
SPOOF_DEV="$LAST_DEV"
cc -x c -o "$WORK/mdworker" - <<'SOURCE'
#include <fcntl.h>
#include <unistd.h>
int main(int argc, char **argv) { int fd = open(argv[argc - 1], O_RDONLY); pause(); return fd < 0; }
SOURCE
"$WORK/mdworker" "$SPOOF_MNT/held.txt" >/dev/null 2>&1 &
SPOOF_PID=$!
register_holder "$SPOOF_PID"
wait_until 5 lsof -a -p "$SPOOF_PID" -- "$SPOOF_MNT" || { echo "FAIL: spoof holder not ready"; FAIL=$((FAIL + 1)); }

OUT="$("$BIN" --eject "$SPOOF_VOL" --json)"
check_eq "spoofed mdworker blocked exit 2" "2" "$?"
FC_TYPE="$(printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); fc=d["failureClass"]; assert isinstance(fc, str), fc; print(fc)')"
check_eq "JSON failureClass is plain snake_case string" "busy" "$FC_TYPE"
check_eq "spoofed mdworker survives default eject" "0" "$(kill -0 "$SPOOF_PID" 2>/dev/null && echo 0 || echo 1)"
check_eq "spoofed drive stays mounted" "0" "$(is_mounted_path "$SPOOF_MNT" && echo 0 || echo 1)"

# Explicit --stop-cli nicely stops the user-owned process via SIGTERM and ejects!
OUT="$("$BIN" --eject "$SPOOF_VOL" --stop-cli)"
check_eq "--stop-cli nicely stops CLI holder and ejects exit 0" "0" "$?"
check_eq "CLI holder exited cleanly" "1" "$(kill -0 "$SPOOF_PID" 2>/dev/null && echo 0 || echo 1)"
wait "$SPOOF_PID" 2>/dev/null || true
retire_holder "$SPOOF_PID"
check_eq "drive unmounted after --stop-cli" "1" "$(is_mounted_path "$SPOOF_MNT" && echo 0 || echo 1)"
check_eq "drive physically detached after --stop-cli" "0" "$(is_detached_dev "$SPOOF_DEV" && echo 0 || echo 1)"

echo "=== 4. Process ignoring SIGTERM must NOT be SIGKILLed ==="
attach_apfs "Stubborn"
STUB_VOL="$(basename "$LAST_MNT")"
STUB_MNT="$LAST_MNT"
cc -x c -o "$WORK/stubborn" - <<'SOURCE'
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
int main(int argc, char **argv) {
    signal(SIGTERM, SIG_IGN);
    int fd = open(argv[argc - 1], O_RDWR | O_CREAT, 0644);
    while (1) sleep(1);
    return fd < 0;
}
SOURCE
"$WORK/stubborn" "$STUB_MNT/held.txt" >/dev/null 2>&1 &
STUB_PID=$!
STUB_START="$(proc_start_stamp "$STUB_PID")"
register_holder "$STUB_PID"
wait_until 5 lsof -a -p "$STUB_PID" -- "$STUB_MNT" || { echo "FAIL: stubborn holder not ready"; FAIL=$((FAIL + 1)); }

INSPECT_OUT="$("$BIN" --inspect "$STUB_VOL")"
check_contains "inspect flags open write handle" "[writing]" "$INSPECT_OUT"

OUT="$("$BIN" --eject "$STUB_VOL" --stop-cli)"
check_eq "stubborn process stays blocked exit 2" "2" "$?"
check_contains "reports stayed open" "Stayed open: stubborn" "$OUT"
check_eq "stubborn process NOT SIGKILLed" "0" "$(kill -0 "$STUB_PID" 2>/dev/null && echo 0 || echo 1)"
safe_kill_verified KILL "$STUB_PID" "$STUB_START"
wait "$STUB_PID" 2>/dev/null || true
retire_holder "$STUB_PID"
"$BIN" --eject "$STUB_VOL" >/dev/null
check_eq "stubborn drive ejects after test cleanup" "0" "$?"

echo "=== 5. Shell with cwd is protected even with --stop-cli ==="
attach_apfs "Shell"
SH_VOL="$(basename "$LAST_MNT")"
SH_MNT="$LAST_MNT"
( cd "$SH_MNT" && exec /bin/zsh -c 'zmodload zsh/zselect && zselect -t 3000' ) >/dev/null 2>&1 &
SH_PID=$!
SH_START="$(proc_start_stamp "$SH_PID")"
register_holder "$SH_PID"
wait_until 5 lsof -a -p "$SH_PID" -- "$SH_MNT" || { echo "FAIL: shell holder not ready"; FAIL=$((FAIL + 1)); }

OUT="$("$BIN" --eject "$SH_VOL" --stop-cli)"
check_eq "shell cwd stays blocked even with --stop-cli" "2" "$?"
check_contains "shell guidance mentions cd ~" "cd ~" "$OUT"
check_eq "shell process survives" "0" "$(kill -0 "$SH_PID" 2>/dev/null && echo 0 || echo 1)"
safe_kill_verified TERM "$SH_PID" "$SH_START"
wait "$SH_PID" 2>/dev/null || true
retire_holder "$SH_PID"
"$BIN" --eject "$SH_VOL" >/dev/null
check_eq "shell drive ejects once shell exits" "0" "$?"

echo "=== 6. Real AppKit GUI app: graceful quit AND cancelled Save refusal ==="
# Build a tiny real .app bundle that holds a file on the drive and either accepts or cancels Quit!
build_test_app() {
    local app_name="$1"
    local decline_quit="$2"
    local bundle="$WORK/${app_name}.app"
    mkdir -p "$bundle/Contents/MacOS"
    cat > "$bundle/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>${app_name}</string>
  <key>CFBundleIdentifier</key><string>io.github.bslisher.CastOffTest.${app_name}</string>
  <key>CFBundleName</key><string>${app_name}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF
    cat > "$WORK/${app_name}.swift" <<EOF
import AppKit
import Darwin
class Delegate: NSObject, NSApplicationDelegate {
    var fd: Int32 = -1
    func applicationDidFinishLaunching(_ n: Notification) {
        if let path = ProcessInfo.processInfo.environment["HOLD_FILE"] {
            fd = open(path, O_RDONLY)
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if ${decline_quit} {
            return .terminateCancel
        }
        if fd >= 0 { close(fd); fd = -1 }
        return .terminateNow
    }
}
let app = NSApplication.shared
let d = Delegate()
app.delegate = d
app.setActivationPolicy(.regular)
app.run()
EOF
    swiftc -swift-version 5 -framework AppKit "$WORK/${app_name}.swift" -o "$bundle/Contents/MacOS/${app_name}"
}

build_test_app "GoodApp" "false"
attach_apfs "GuiGood"
GUI1_VOL="$(basename "$LAST_MNT")"
GUI1_MNT="$LAST_MNT"
GUI1_DEV="$LAST_DEV"
HOLD_FILE="$GUI1_MNT/held.txt" "$WORK/GoodApp.app/Contents/MacOS/GoodApp" >/dev/null 2>&1 &
GUI1_PID=$!
register_holder "$GUI1_PID"
wait_until 8 lsof -a -p "$GUI1_PID" -- "$GUI1_MNT" || { echo "FAIL: GoodApp holder not ready"; FAIL=$((FAIL + 1)); }

OUT="$("$BIN" --eject "$GUI1_VOL")"
check_eq "GUI app blocked without --quit-apps" "2" "$?"
check_eq "GUI app stays alive without --quit-apps" "0" "$(kill -0 "$GUI1_PID" 2>/dev/null && echo 0 || echo 1)"

OUT="$("$BIN" --eject "$GUI1_VOL" --quit-apps)"
check_eq "GUI app gracefully quits with --quit-apps and ejects" "0" "$?"
check_contains "reports GoodApp exited cleanly" "GoodApp" "$OUT"
check_eq "GoodApp terminated" "1" "$(kill -0 "$GUI1_PID" 2>/dev/null && echo 0 || echo 1)"
wait "$GUI1_PID" 2>/dev/null || true
retire_holder "$GUI1_PID"
check_eq "GUI drive unmounted" "1" "$(is_mounted_path "$GUI1_MNT" && echo 0 || echo 1)"
check_eq "GUI drive physically detached" "0" "$(is_detached_dev "$GUI1_DEV" && echo 0 || echo 1)"

build_test_app "UnsavedApp" "true"
attach_apfs "GuiCancel"
GUI2_VOL="$(basename "$LAST_MNT")"
GUI2_MNT="$LAST_MNT"
HOLD_FILE="$GUI2_MNT/held.txt" "$WORK/UnsavedApp.app/Contents/MacOS/UnsavedApp" >/dev/null 2>&1 &
GUI2_PID=$!
GUI2_START="$(proc_start_stamp "$GUI2_PID")"
register_holder "$GUI2_PID"
wait_until 8 lsof -a -p "$GUI2_PID" -- "$GUI2_MNT" || { echo "FAIL: UnsavedApp holder not ready"; FAIL=$((FAIL + 1)); }

OUT="$("$BIN" --eject "$GUI2_VOL" --quit-apps)"
check_eq "UnsavedApp declining Quit stays blocked exit 2" "2" "$?"
check_contains "reports UnsavedApp stayed open" "Stayed open: UnsavedApp" "$OUT"
check_eq "UnsavedApp NOT force-killed" "0" "$(kill -0 "$GUI2_PID" 2>/dev/null && echo 0 || echo 1)"
safe_kill_verified KILL "$GUI2_PID" "$GUI2_START"
wait "$GUI2_PID" 2>/dev/null || true
retire_holder "$GUI2_PID"
"$BIN" --eject "$GUI2_VOL" >/dev/null
check_eq "UnsavedApp drive ejects after cleanup" "0" "$?"

echo "=== 7. Nested disk image mounted from outer drive ==="
attach_apfs "Outer" "60m"
OUTER_VOL="$(basename "$LAST_MNT")"
OUTER_MNT="$LAST_MNT"
OUTER_DEV="$LAST_DEV"
INNER_VOL="CO_${RUN_ID}_Inner"
hdiutil create -quiet -size 20m -fs APFS -volname "$INNER_VOL" "$OUTER_MNT/inner.dmg"
INNER_PLIST="$(hdiutil attach -plist -nobrowse "$OUTER_MNT/inner.dmg")"
INNER_DEV="$(printf '%s' "$INNER_PLIST" | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); print(d["system-entities"][0]["dev-entry"])')"
INNER_MNT="$(printf '%s' "$INNER_PLIST" | python3 -c 'import plistlib,sys; d=plistlib.loads(sys.stdin.buffer.read()); print(next(e["mount-point"] for e in d["system-entities"] if "mount-point" in e))')"
ATTACHED_DEVS+=("$INNER_DEV")
OWNED_MOUNTS+=("$INNER_MNT")
check_eq "nested image passes ownership verification" "0" "$(is_owned_dev "$INNER_DEV" && echo 0 || echo 1)"
wait_until 5 is_mounted_path "$INNER_MNT"

OUT="$("$BIN" --inspect "$OUTER_VOL")"
check_contains "inspect detects nested disk image" "nested disk image:" "$OUT"

OUT="$("$BIN" --eject "$OUTER_VOL")"
check_eq "outer drive blocked by nested image without flag" "2" "$?"

OUT="$("$BIN" --eject "$OUTER_VOL" --eject-nested-images)"
check_eq "--eject-nested-images cleanly ejects inner then outer" "0" "$?"
check_eq "inner image unmounted" "1" "$(is_mounted_path "$INNER_MNT" && echo 0 || echo 1)"
check_eq "inner image physically detached" "0" "$(is_detached_dev "$INNER_DEV" && echo 0 || echo 1)"
check_eq "outer drive unmounted" "1" "$(is_mounted_path "$OUTER_MNT" && echo 0 || echo 1)"
check_eq "outer drive physically detached" "0" "$(is_detached_dev "$OUTER_DEV" && echo 0 || echo 1)"

echo "=== 8. Passive --wait with --timeout ==="
attach_apfs "Wait"
WAIT_VOL="$(basename "$LAST_MNT")"
WAIT_MNT="$LAST_MNT"
WAIT_DEV="$LAST_DEV"
/usr/bin/tail -f "$WAIT_MNT/held.txt" >/dev/null 2>&1 &
WAIT_PID=$!
WAIT_START="$(proc_start_stamp "$WAIT_PID")"
register_holder "$WAIT_PID"
wait_until 5 lsof -a -p "$WAIT_PID" -- "$WAIT_MNT" || { echo "FAIL: wait holder not ready"; FAIL=$((FAIL + 1)); }

"$BIN" --eject "$WAIT_VOL" --wait --timeout 2 >/dev/null 2>&1
check_eq "--wait --timeout 2 exits 5 when still busy" "5" "$?"
check_eq "passive wait did NOT kill holder" "0" "$(kill -0 "$WAIT_PID" 2>/dev/null && echo 0 || echo 1)"

( sleep 3; safe_kill_verified TERM "$WAIT_PID" "$WAIT_START" ) &
OUT="$("$BIN" --eject "$WAIT_VOL" --wait --timeout 20 2>/dev/null)"
check_eq "--wait ejects cleanly once holder finishes" "0" "$?"
wait "$WAIT_PID" 2>/dev/null || true
retire_holder "$WAIT_PID"
check_eq "waited drive is unmounted" "1" "$(is_mounted_path "$WAIT_MNT" && echo 0 || echo 1)"
check_eq "waited drive physically detached" "0" "$(is_detached_dev "$WAIT_DEV" && echo 0 || echo 1)"

echo "=== 9. Multi-volume physical disk ==="
MV_DMG="$WORK/CO_${RUN_ID}_Split.dmg"
MV1="CO_${RUN_ID}_PartA"
MV2="CO_${RUN_ID}_PartB"
hdiutil create -quiet -size 120m -layout GPTSPUD -fs JHFS+ -volname "$MV1" "$MV_DMG"
MV_PLIST="$(hdiutil attach -plist -nobrowse "$MV_DMG")"
MV_DEV="$(printf '%s' "$MV_PLIST" | extract_whole_dev)"
ATTACHED_DEVS+=("$MV_DEV")
if ! is_owned_dev "$MV_DEV"; then
    echo "FATAL: ownership verification failed for $MV_DEV" >&2
    exit 1
fi
diskutil partitionDisk "$MV_DEV" 2 GPT JHFS+ "$MV1" 50% JHFS+ "$MV2" R >/dev/null
wait_until 8 is_mounted_path "/Volumes/$MV1"
wait_until 8 is_mounted_path "/Volumes/$MV2"

LIST_OUT="$("$BIN" --list)"
check_contains "groups multi-volume disk together" "$MV1, $MV2" "$LIST_OUT"
"$BIN" --eject "$MV1" >/dev/null
check_eq "multi-volume disk ejects exit 0" "0" "$?"
check_eq "first partition unmounted" "1" "$(is_mounted_path "/Volumes/$MV1" && echo 0 || echo 1)"
check_eq "second partition unmounted" "1" "$(is_mounted_path "/Volumes/$MV2" && echo 0 || echo 1)"
check_eq "multi-volume disk physically detached" "0" "$(is_detached_dev "$MV_DEV" && echo 0 || echo 1)"

echo "=== 10. Memory-mapped (mmap) file holder detected cleanly ==="
attach_apfs "Mmap"
MM_VOL="$(basename "$LAST_MNT")"
MM_MNT="$LAST_MNT"
MM_DEV="$LAST_DEV"
cc -x c -o "$WORK/mmapholder" - <<'SOURCE'
#include <fcntl.h>
#include <sys/mman.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int fd = open(argv[argc - 1], O_RDONLY);
    if (fd < 0) return 1;
    void *p = mmap(NULL, 4096, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return 2;
    pause();
    return 0;
}
SOURCE
"$WORK/mmapholder" "$MM_MNT/held.txt" >/dev/null 2>&1 &
MM_PID=$!
register_holder "$MM_PID"
wait_until 5 lsof -a -p "$MM_PID" -- "$MM_MNT" || { echo "FAIL: mmap holder not ready"; FAIL=$((FAIL + 1)); }

OUT="$("$BIN" --eject "$MM_VOL")"
check_eq "mmap holder blocks default eject exit 2" "2" "$?"
check_contains "mmap holder is named" "mmapholder" "$OUT"
OUT="$("$BIN" --eject "$MM_VOL" --stop-cli)"
check_eq "mmap holder stopped cleanly with --stop-cli" "0" "$?"
wait "$MM_PID" 2>/dev/null || true
retire_holder "$MM_PID"
check_eq "mmap drive unmounted" "1" "$(is_mounted_path "$MM_MNT" && echo 0 || echo 1)"
check_eq "mmap drive physically detached" "0" "$(is_detached_dev "$MM_DEV" && echo 0 || echo 1)"

echo "=== 11. Unmounted-but-attached disk recovery via CLI + per-attachment --expect-identity ==="
attach_apfs "UnmountedRecovery"
UR_MNT="$LAST_MNT"
UR_DEV="$LAST_DEV"
UR_BSD="${UR_DEV#/dev/}"
UR_TOKEN="$("$BIN" --inspect "$UR_BSD" --json | python3 -c '
import json, struct, sys, urllib.parse
d = json.load(sys.stdin)["drive"]["identity"]
ts = float(d["appearanceTime"])
hex_bits = struct.unpack(">Q", struct.pack(">d", ts))[0]
parts = [f"attach:0x{hex_bits:x}"]
if d.get("mediaUUID"):
    parts.append("media:" + d["mediaUUID"])
if d.get("devicePath"):
    parts.append("dev:" + urllib.parse.quote(d["devicePath"], safe="-_.~"))
print(",".join(parts))
')"
UR_WRONG_ATTACH="$(printf '%s' "$UR_TOKEN" | python3 -c '
import struct, sys
tok = sys.stdin.read().strip()
parts = tok.split(",")
# Shift timestamp by 0.005s (<10ms!) to verify exact lossless bit-matching!
orig_bits = int(parts[0].split("0x")[1], 16)
orig_ts = struct.unpack(">d", struct.pack(">Q", orig_bits))[0]
shifted_bits = struct.unpack(">Q", struct.pack(">d", orig_ts + 0.005))[0]
parts[0] = f"attach:0x{shifted_bits:x}"
print(",".join(parts))
')"
# While still mounted, --eject-only MUST refuse without unmounting!
"$BIN" --eject "$UR_BSD" --eject-only --expect-identity "$UR_TOKEN" >/dev/null
check_eq "--eject-only refuses mounted disk exit 1" "1" "$?"
check_eq "--eject-only leaves mounted disk mounted" "0" "$(is_mounted_path "$UR_MNT" && echo 0 || echo 1)"

diskutil unmountDisk "$UR_DEV" >/dev/null
check_eq "recovery disk is unmounted before CastOff call" "1" "$(is_mounted_path "$UR_MNT" && echo 0 || echo 1)"
check_eq "recovery disk is still physically attached" "1" "$(is_detached_dev "$UR_DEV" && echo 0 || echo 1)"

"$BIN" --eject "$UR_BSD" --eject-only --expect-identity "$UR_WRONG_ATTACH" >/dev/null
check_eq "--expect-identity rejects same UUID with different attachment timestamp exit 3" "3" "$?"
check_eq "mismatched retry leaves recovery disk attached" "1" "$(is_detached_dev "$UR_DEV" && echo 0 || echo 1)"

OUT="$("$BIN" --eject "$UR_BSD" --eject-only --expect-identity "$UR_TOKEN" --json)"
check_eq "CastOff --eject <bsd> --eject-only --expect-identity ejects unmounted recovery disk exit 0" "0" "$?"
UR_MSG_OK="$(printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); m=d["message"]; assert d["status"]=="ejected"; assert "Safe to unplug" not in m; assert "Disk image detached" in m and "external drive" in m, m; print("ok")')"
check_eq "disk image --eject-only JSON reminds about external drive and never says Safe to unplug" "ok" "$UR_MSG_OK"
check_eq "recovery disk physically detached" "0" "$(is_detached_dev "$UR_DEV" && echo 0 || echo 1)"

echo "=== 12. Sibling volume mounted outside /Volumes (idle AND busy on custom mount!) ==="
SIB_DMG="$WORK/CO_${RUN_ID}_Sib.dmg"
SIB1="CO_${RUN_ID}_SibVol"
SIB2="CO_${RUN_ID}_SibCustom"
mkdir -p "$WORK/custom_mnt"
CUSTOM_MNT="$(cd "$WORK/custom_mnt" && pwd -P)"
hdiutil create -quiet -size 120m -layout GPTSPUD -fs JHFS+ -volname "$SIB1" "$SIB_DMG"
SIB_PLIST="$(hdiutil attach -plist -nobrowse "$SIB_DMG")"
SIB_DEV="$(printf '%s' "$SIB_PLIST" | extract_whole_dev)"
ATTACHED_DEVS+=("$SIB_DEV")
if ! is_owned_dev "$SIB_DEV"; then
    echo "FATAL: ownership verification failed before partitioning $SIB_DEV" >&2
    exit 1
fi
diskutil partitionDisk "$SIB_DEV" 2 GPT JHFS+ "$SIB1" 50% JHFS+ "$SIB2" R >/dev/null || { echo "FATAL: partitionDisk failed on $SIB_DEV" >&2; exit 1; }
wait_until 8 is_mounted_path "/Volumes/$SIB1" || { echo "FATAL: $SIB1 did not mount" >&2; exit 1; }
wait_until 8 is_mounted_path "/Volumes/$SIB2" || { echo "FATAL: $SIB2 did not mount" >&2; exit 1; }
SIB2_DEV="$(diskutil info -plist "/Volumes/$SIB2" | plutil -extract DeviceNode raw -o - -)"
diskutil unmount "/Volumes/$SIB2" >/dev/null || { echo "FATAL: unmount $SIB2 failed" >&2; exit 1; }
diskutil mount -mountPoint "$CUSTOM_MNT" "$SIB2_DEV" >/dev/null || { echo "FATAL: custom mount failed" >&2; exit 1; }
wait_until 5 is_mounted_path "$CUSTOM_MNT" || { echo "FATAL: $CUSTOM_MNT did not appear" >&2; exit 1; }
printf 'busy\n' > "$CUSTOM_MNT/busy.txt"

SIB_INSPECT="$("$BIN" --inspect "$SIB1")"
check_contains "custom-mountpoint sibling volume is discovered on same physical disk" "$CUSTOM_MNT" "$SIB_INSPECT"

# Hold a file open ONLY on the custom-mounted sibling outside /Volumes!
# Even if /Volumes/$SIB1 unmounts first, Cast Off MUST return exit 2 naming tail (NOT exit 4!).
/usr/bin/tail -f "$CUSTOM_MNT/busy.txt" >/dev/null 2>&1 &
SIB_PID=$!
register_holder "$SIB_PID"
wait_until 5 lsof -a -p "$SIB_PID" -- "$CUSTOM_MNT" || { echo "FAIL: custom-mount holder not ready"; FAIL=$((FAIL + 1)); }

SIB_OUT="$("$BIN" --eject "$SIB1")"
check_eq "busy custom-mountpoint sibling returns exit 2 (NOT exit 4)" "2" "$?"
check_contains "busy custom-mountpoint sibling reports real holder tail" "tail" "$SIB_OUT"
check_eq "holder on custom-mountpoint sibling survives default eject" "0" "$(kill -0 "$SIB_PID" 2>/dev/null && echo 0 || echo 1)"

SIB_BSD="${SIB_DEV#/dev/}"
if ! is_mounted_path "/Volumes/$SIB1"; then
    if ! is_owned_dev "$SIB_DEV"; then
        echo "FATAL: ownership verification failed before remounting $SIB_DEV" >&2
        exit 1
    fi
    diskutil mountDisk "$SIB_DEV" >/dev/null 2>&1 || true
    wait_until 5 is_mounted_path "/Volumes/$SIB1" || true
fi
"$BIN" --eject "$SIB1" --stop-cli >/dev/null
check_eq "disk with busy custom-mountpoint sibling ejects cleanly with --stop-cli exit 0" "0" "$?"
if wait_until 5 bash -c "! kill -0 $SIB_PID 2>/dev/null"; then
    wait "$SIB_PID" 2>/dev/null || true
    retire_holder "$SIB_PID"
fi
check_eq "custom-mountpoint sibling unmounted" "1" "$(is_mounted_path "$CUSTOM_MNT" && echo 0 || echo 1)"
check_eq "custom-mountpoint disk physically detached" "0" "$(is_detached_dev "$SIB_DEV" && echo 0 || echo 1)"

echo "=== 13. build.sh upgrade: aborts on active operation gate, cleanly quits idle running instance (exit 0) ==="
UPGRADE_DIR="$WORK/Apps"
INSTALL_DIR="$UPGRADE_DIR" "$(cd "$(dirname "$0")/.." && pwd)/build.sh" --no-open >/dev/null
check_eq "initial build.sh --no-open install succeeds" "0" "$?"
"$UPGRADE_DIR/CastOff.app/Contents/MacOS/CastOff" >/dev/null 2>&1 &
RUNNING_INST_PID=$!
register_holder "$RUNNING_INST_PID"
sleep 1
check_eq "disposable installed CastOff instance is running before upgrade" "0" "$(kill -0 "$RUNNING_INST_PID" 2>/dev/null && echo 0 || echo 1)"

# 13a. While an active operation holds a shared lock on `_operation_gate.lock`, build.sh MUST abort
# without killing the running instance!
GATE_LOCK_FILE="$HOME/Library/Caches/io.github.bslisher.CastOff/locks/_operation_gate.lock"
mkdir -p "$(dirname "$GATE_LOCK_FILE")"
python3 -c 'import fcntl, sys, time; f = open(sys.argv[1], "a+"); fcntl.flock(f, fcntl.LOCK_SH); time.sleep(30)' "$GATE_LOCK_FILE" >/dev/null 2>&1 &
LOCK_HOLDER_PID=$!
LOCK_HOLDER_START="$(proc_start_stamp "$LOCK_HOLDER_PID")"
register_holder "$LOCK_HOLDER_PID"
wait_until 5 test -f "$GATE_LOCK_FILE" || { echo "FAIL: gate lock file not created"; FAIL=$((FAIL + 1)); }
sleep 0.2
INSTALL_DIR="$UPGRADE_DIR" "$(cd "$(dirname "$0")/.." && pwd)/build.sh" --no-open >/dev/null 2>&1
check_eq "build.sh aborts upgrade while operation gate is held" "1" "$?"
check_eq "running CastOff instance survives aborted upgrade" "0" "$(kill -0 "$RUNNING_INST_PID" 2>/dev/null && echo 0 || echo 1)"
safe_kill_verified TERM "$LOCK_HOLDER_PID" "$LOCK_HOLDER_START"
if wait_until 5 bash -c "! kill -0 $LOCK_HOLDER_PID 2>/dev/null"; then
    wait "$LOCK_HOLDER_PID" 2>/dev/null || true
    retire_holder "$LOCK_HOLDER_PID"
fi

# 13b. Once idle, build.sh cleanly terminates the running instance (exit status 0!) and upgrades.
INSTALL_DIR="$UPGRADE_DIR" "$(cd "$(dirname "$0")/.." && pwd)/build.sh" --no-open >/dev/null
check_eq "upgrade build.sh --no-open over idle running instance succeeds" "0" "$?"
if wait_until 5 bash -c "! kill -0 $RUNNING_INST_PID 2>/dev/null"; then
    wait "$RUNNING_INST_PID"
    RUNNING_EXIT=$?
    retire_holder "$RUNNING_INST_PID"
    check_eq "previous running CastOff instance exited cleanly with status 0" "0" "$RUNNING_EXIT"
else
    check_eq "previous running CastOff instance exited cleanly within 5s" "exited" "still-running"
fi
"$UPGRADE_DIR/CastOff.app/Contents/MacOS/CastOff" --version >/dev/null
check_eq "upgraded bundle runs --version cleanly" "0" "$?"

# 13c. Failure-injection rollback test: if the same-filesystem atomic swap fails,
# the previously installed CastOff.app MUST be restored intact and still run --version!
CASTOFF_TEST_INJECT_SWAP_FAIL=1 INSTALL_DIR="$UPGRADE_DIR" "$(cd "$(dirname "$0")/.." && pwd)/build.sh" --no-open >/dev/null 2>&1
check_eq "injected swap failure exits non-zero" "1" "$?"
"$UPGRADE_DIR/CastOff.app/Contents/MacOS/CastOff" --version >/dev/null
check_eq "rollback restores working previous bundle after swap failure" "0" "$?"

echo
echo "Integration tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
