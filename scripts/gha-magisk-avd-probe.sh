#!/usr/bin/env bash
# Disposable API 31 AVD experiment: patch its ramdisk with Magisk, cold boot, inspect.
set -euo pipefail

API_LEVEL=31
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK_ROOT" ] || { echo 'ANDROID_HOME / ANDROID_SDK_ROOT is unset' >&2; exit 2; }
RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
export PATH="$SDK_ROOT/platform-tools:$SDK_ROOT/cmdline-tools/latest/bin:$PATH"
AVD_NAME="gkui-magisk-api-${API_LEVEL}"
AVD_HOME="$HOME/.android/avd"
export ANDROID_AVD_HOME="$AVD_HOME"
IMAGE_DIR="$SDK_ROOT/system-images/android-${API_LEVEL}/google_apis/x86_64"
RAMDISK="$IMAGE_DIR/ramdisk.img"
MAGISK_VERSION=v31.1
MAGISK_ASSET=app-debug.apk
MAGISK_SHA256=b983c975663feebaaf0bcc63fe57a8c4406914ec2b4a08fa3259bca817a10778
PATCHER_COMMIT=2561f3f06d523b038bb7055522cb024b33995f17
REPORT="$RUNNER_TEMP/magisk-avd-api-${API_LEVEL}.md"
EMULATOR_LOG="$RUNNER_TEMP/magisk-emulator-api-${API_LEVEL}.log"
PATCH_LOG="$RUNNER_TEMP/magisk-patch-api-${API_LEVEL}.log"
ADB="$SDK_ROOT/platform-tools/adb"
EMULATOR="$SDK_ROOT/emulator/emulator"
AVDMANAGER="$SDK_ROOT/cmdline-tools/latest/bin/avdmanager"
EMULATOR_PID=''
PHASE=initialization
mkdir -p "$RUNNER_TEMP"

annotate() {
  local level="$1" title="$2" message="$3"
  message="$(printf '%s' "$message" | tr -cd '[:alnum:] .,:_=/+-')"
  printf '::%s title=%s::%s\n' "$level" "$title" "$message"
}

on_error() {
  local rc="$1" line="$2" command="$3"
  annotate error "Magisk AVD experiment" "phase=$PHASE rc=$rc line=$line command=$command"
  return "$rc"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

finish() {
  rc=$?
  if [ -n "$EMULATOR_PID" ]; then
    "$ADB" emu kill >/dev/null 2>&1 || true
    wait "$EMULATOR_PID" >/dev/null 2>&1 || true
  fi
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ] && [ -f "$REPORT" ]; then
    cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
  fi
  if [ "$rc" -ne 0 ]; then
    for log in "$PATCH_LOG" "$EMULATOR_LOG"; do
      [ -f "$log" ] || continue
      while IFS= read -r line; do
        annotate notice "Magisk diagnostic" "$(printf '%s' "$line" | cut -c1-400)"
      done < <(tail -n 25 "$log")
    done
  fi
  exit "$rc"
}
trap finish EXIT

for tool in "$ADB" "$EMULATOR" "$AVDMANAGER"; do
  [ -x "$tool" ] || { echo "Missing Android tool: $tool" >&2; exit 2; }
done
[ -f "$RAMDISK" ] || { echo "Missing AVD ramdisk: $RAMDISK" >&2; exit 2; }

PHASE=avd-create
annotate notice "Magisk AVD" "Creating Android API 31 x86_64 AVD"
if [ -e /dev/kvm ]; then sudo chmod 666 /dev/kvm; fi
mkdir -p "$AVD_HOME"
printf 'no\n' | "$AVDMANAGER" create avd --force --name "$AVD_NAME" \
  --package "system-images;android-${API_LEVEL};google_apis;x86_64" > "$RUNNER_TEMP/avd-create.log" 2>&1

cp "$RAMDISK" "$RUNNER_TEMP/ramdisk.original.img"
sha256sum "$RUNNER_TEMP/ramdisk.original.img" > "$RUNNER_TEMP/ramdisk.original.sha256"

# Pin the community AVD patch helper to an immutable commit. Remove its optional
# raw.githubusercontent.com busybox fetch; Magisk's APK provides the matching
# x86/x86_64 tools, and CI only allows github.com/API/codeload endpoints.
git init "$RUNNER_TEMP/MagiskOnEmulator" >/dev/null
git -C "$RUNNER_TEMP/MagiskOnEmulator" remote add origin https://github.com/shakalaca/MagiskOnEmulator.git
git -C "$RUNNER_TEMP/MagiskOnEmulator" fetch --depth=1 origin "$PATCHER_COMMIT"
git -C "$RUNNER_TEMP/MagiskOnEmulator" checkout --detach FETCH_HEAD >/dev/null
python3 - "$RUNNER_TEMP/MagiskOnEmulator/process.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
start = s.index("# Use x86_64 busybox instead of built-in one.")
end = s.index("# END", start) + len("# END")
s = s[:start] + "# Keep the pinned helper/APK busybox; do not download an unpinned binary.\n" + s[end:]
old = "pm install -r $MAGISK_DIR/magisk.apk > /dev/null"
if old not in s:
    raise SystemExit("pinned helper Magisk installer command changed")
s = s.replace(old, "pm install -r $MAGISK_DIR/magisk.apk")
p.write_text(s)
PY

PHASE=download-and-prepare
annotate notice "Magisk AVD" "Downloading pinned official Magisk $MAGISK_VERSION APK"
export GH_TOKEN="${GH_TOKEN:?GH_TOKEN is required}"
gh release download "$MAGISK_VERSION" -R topjohnwu/Magisk \
  -p "$MAGISK_ASSET" -D "$RUNNER_TEMP"
MAGISK_APK="$RUNNER_TEMP/$MAGISK_ASSET"
printf '%s  %s\n' "$MAGISK_SHA256" "$MAGISK_APK" | sha256sum --check --status || {
  echo 'Official Magisk APK digest mismatch' >&2
  exit 1
}
cp "$RUNNER_TEMP/ramdisk.original.img" "$RUNNER_TEMP/MagiskOnEmulator/ramdisk.img"
cp "$MAGISK_APK" "$RUNNER_TEMP/MagiskOnEmulator/magisk.apk"

PHASE=boot-stock-avd
annotate notice "Magisk AVD" "Starting stock AVD before ramdisk patch"
"$EMULATOR" -avd "$AVD_NAME" -no-window -no-snapshot -noaudio -no-boot-anim \
  -gpu swiftshader_indirect -accel auto > "$EMULATOR_LOG" 2>&1 &
EMULATOR_PID=$!
timeout 120 "$ADB" wait-for-device
annotate notice "Magisk AVD" "Stock AVD connected to adb"
for _ in $(seq 1 180); do
  if [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then break; fi
  sleep 2
done
[ "$("$ADB" shell getprop sys.boot_completed | tr -d '\r')" = 1 ] || {
  echo 'Unpatched AVD did not finish booting' >&2; exit 1;
}
annotate notice "Magisk AVD" "Stock AVD fully booted"

{
  echo "Creating API ${API_LEVEL} AVD and patching its ramdisk with Magisk ${MAGISK_VERSION}."
  echo "AVD image: $("$ADB" shell getprop ro.build.fingerprint | tr -d '\r')"
  echo "Original ramdisk SHA-256: $(cut -d' ' -f1 "$RUNNER_TEMP/ramdisk.original.sha256")"
} > "$REPORT"

PHASE=patch-ramdisk
annotate notice "Magisk AVD" "Running pinned MagiskOnEmulator ramdisk patch"
(
  cd "$RUNNER_TEMP/MagiskOnEmulator"
  bash ./patch.sh
) > "$PATCH_LOG" 2>&1 || {
  cat "$PATCH_LOG" >&2
  exit 1
}
[ -s "$RUNNER_TEMP/MagiskOnEmulator/ramdisk.img" ] || {
  echo 'Patcher did not produce ramdisk.img' >&2; exit 1;
}
annotate notice "Magisk AVD" "Ramdisk patched; shutting down stock AVD"

# Stop the stock image before replacing its ramdisk, then cold boot the patched image.
"$ADB" emu kill >/dev/null 2>&1 || true
wait "$EMULATOR_PID" >/dev/null 2>&1 || true
EMULATOR_PID=''
cp "$RUNNER_TEMP/MagiskOnEmulator/ramdisk.img" "$RUNNER_TEMP/ramdisk.patched.img"
cp "$RUNNER_TEMP/ramdisk.patched.img" "$RAMDISK"
printf 'Patched ramdisk SHA-256: %s\n' "$(sha256sum "$RAMDISK" | cut -d' ' -f1)" >> "$REPORT"
PHASE=boot-patched-avd
annotate notice "Magisk AVD" "Cold-booting AVD with patched ramdisk"
"$EMULATOR" -avd "$AVD_NAME" -no-window -no-snapshot -noaudio -no-boot-anim \
  -gpu swiftshader_indirect -accel auto > "$EMULATOR_LOG" 2>&1 &
EMULATOR_PID=$!
timeout 120 "$ADB" wait-for-device
annotate notice "Magisk AVD" "Patched AVD connected to adb"
booted=no
for _ in $(seq 1 180); do
  if [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then booted=yes; break; fi
  sleep 2
done
[ "$booted" = yes ] || { echo 'Patched AVD did not finish booting' >&2; exit 1; }
PHASE=verify-magisk
annotate notice "Magisk AVD" "Patched AVD reached sys.boot_completed"

MAGISK_PACKAGE_PATH="$("$ADB" shell pm path com.topjohnwu.magisk 2>&1 | tr -d '\r' || true)"
if [ -z "$MAGISK_PACKAGE_PATH" ]; then
  MAGISK_INSTALL_LOG="$("$ADB" install -r "$MAGISK_APK" 2>&1)" || {
    annotate error "Magisk APK install" "API $API_LEVEL install failed: $MAGISK_INSTALL_LOG"
    exit 1
  }
  printf 'Magisk APK fallback install: %s\\n' "$MAGISK_INSTALL_LOG" | tee -a "$REPORT"
  MAGISK_PACKAGE_PATH="$("$ADB" shell pm path com.topjohnwu.magisk 2>&1 | tr -d '\r' || true)"
fi
MAGISK_CLI="$(timeout 15 "$ADB" shell su 0 sh -c '/data/user_de/0/com.topjohnwu.magisk/install/magisk -v' 2>&1 | tr -d '\r' || true)"
MAGISK_DAEMON="$("$ADB" shell pidof magiskd 2>&1 | tr -d '\r' || true)"
SU_PROBE="$(timeout 30 "$ADB" shell su 0 id 2>&1 | tr -d '\r' || true)"
{
  echo "Post-patch fingerprint: $("$ADB" shell getprop ro.build.fingerprint | tr -d '\r')"
  echo "Magisk package: $MAGISK_PACKAGE_PATH"
  echo "Magisk CLI: $MAGISK_CLI"
  echo "Magisk daemon: $MAGISK_DAEMON"
  echo "su probe: $SU_PROBE"
} | tee -a "$REPORT"
annotate notice "Magisk state" "package=$MAGISK_PACKAGE_PATH cli=$MAGISK_CLI daemon=$MAGISK_DAEMON su=$SU_PROBE"

if [ -z "$MAGISK_PACKAGE_PATH" ]; then
  annotate error "Magisk AVD experiment" "Magisk manager package missing after patched boot"
  echo 'Magisk Manager package was not installed' >&2
  exit 1
fi
if ! printf '%s' "$SU_PROBE" | grep -q 'uid=0(root)'; then
  annotate error "Magisk AVD experiment" "patched boot completed; package=$MAGISK_PACKAGE_PATH cli=$MAGISK_CLI daemon=$MAGISK_DAEMON su=$SU_PROBE"
  echo 'Magisk su did not return uid=0(root); inspect report and emulator logs' >&2
  exit 1
fi
annotate notice "Magisk AVD" "Magisk su verified: $SU_PROBE; CLI=$MAGISK_CLI"
echo 'Magisk ramdisk patch, cold boot, and su root check passed.' >> "$REPORT"

if [ "${VERIFY_GKUI_MODULE:-0}" = 1 ]; then
  PHASE=build-and-flash-gkui-module
  MODULE_PROBE_LOG="$RUNNER_TEMP/gkui-module-probe-console.log"
  annotate notice "Magisk module probe" "Building and installing the normal GKUI-Pack module on this disposable API 31 AVD"
  if ! MAGISK_APK="$MAGISK_APK" bash "$(dirname "${BASH_SOURCE[0]}")/gha-magisk-module-probe.sh" > "$MODULE_PROBE_LOG" 2>&1; then
    MODULE_FAILURE="$(grep -E '::error|phase=|FAIL' "$MODULE_PROBE_LOG" | tail -n 4 | tr '\n' ' ' | cut -c1-1800 || true)"
    [ -n "$MODULE_FAILURE" ] || MODULE_FAILURE="module probe returned nonzero; last output: $(tail -n 8 "$MODULE_PROBE_LOG" | tr '\n' ' ' | cut -c1-1200)"
    annotate error "GKUI module probe failure" "$MODULE_FAILURE"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      {
        printf '\n## GKUI module probe failure details\n\n```text\n'
        tail -n 120 "$MODULE_PROBE_LOG"
        printf '\n```\n'
      } >> "$GITHUB_STEP_SUMMARY"
    fi
    tail -n 80 "$MODULE_PROBE_LOG" >&2
    exit 1
  fi
  cat "$MODULE_PROBE_LOG"
fi
