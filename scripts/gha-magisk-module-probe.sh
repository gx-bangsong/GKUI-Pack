#!/usr/bin/env bash
# Install the real, freshly-built GKUI-Pack Magisk module into the running API 31 AVD.
# Invoked by gha-magisk-avd-probe.sh only after Magisk's su root check has passed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
ADB="${ADB:-$SDK_ROOT/platform-tools/adb}"
APK_DIR="$RUNNER_TEMP/gkui-module-apks"
DIST_DIR="$RUNNER_TEMP/gkui-module-dist"
DOWNLOAD_DIR="$RUNNER_TEMP/gkui-module-downloads"
REPORT="$RUNNER_TEMP/gkui-module-api-31.md"
BUILD_LOG="$RUNNER_TEMP/gkui-module-build.log"
INSTALL_LOG="$RUNNER_TEMP/gkui-module-install.log"
MANAGER_LOG="$RUNNER_TEMP/magisk-manager-launch-api31.log"
MAGISK_SETUP_LOG="$RUNNER_TEMP/magisk-avd-runtime-setup-api31.log"
DEVICE_ZIP=/data/local/tmp/GKUI-Pack-api31.zip
MAGISK_CLI=''
MODULE_ID=gkui-pack
ADB_ROOT_LOG="$RUNNER_TEMP/adb-root-api31.log"
MODULE_STATE_LOG="$RUNNER_TEMP/gkui-module-state-api31.log"
PREBOOT_MODULE_LOG="$RUNNER_TEMP/gkui-module-preboot-state-api31.log"
PHASE=initialization

device_root() {
  "$ADB" shell "$@"
}

ensure_adb_root() {
  local identity
  "$ADB" root > "$ADB_ROOT_LOG" 2>&1 || return 1
  "$ADB" wait-for-device || return 1
  identity="$(device_root id 2>&1 | tr -d '\r')"
  printf '%s\n' "$identity" >> "$ADB_ROOT_LOG"
  printf '%s' "$identity" | grep -q 'uid=0(root)' || return 1
}

mkdir -p "$APK_DIR" "$DIST_DIR" "$DOWNLOAD_DIR"
: > "$REPORT"
printf '# GKUI-Pack Magisk module install probe (Android API 31)\n\n' >> "$REPORT"

annotate() {
  local level="$1" title="$2" message="$3"
  message="$(printf '%s' "$message" | tr -cd '[:alnum:] .,:_=/+-')"
  printf '::%s title=%s::%s\n' "$level" "$title" "$message"
}

on_error() {
  local rc="$1" line="$2" command="$3" log_file line_text
  annotate error "GKUI module probe" "phase=$PHASE rc=$rc line=$line command=$command"
  for log_file in "$BUILD_LOG" "$INSTALL_LOG" "$MANAGER_LOG" "$MAGISK_SETUP_LOG" "$ADB_ROOT_LOG" "$MODULE_STATE_LOG" "$PREBOOT_MODULE_LOG"; do
    [ -f "$log_file" ] || continue
    while IFS= read -r line_text; do
      annotate notice "GKUI module diagnostic" "$(printf '%s' "$line_text" | cut -c1-300)"
    done < <(tail -n 40 "$log_file")
  done
  return "$rc"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

fail() {
  annotate error "GKUI module probe" "phase=$PHASE $*"
  printf '\n**FAIL (phase=%s):** %s\n' "$PHASE" "$*" >> "$REPORT"
  for log_file in "$BUILD_LOG" "$INSTALL_LOG" "$MANAGER_LOG" "$MAGISK_SETUP_LOG" "$ADB_ROOT_LOG" "$MODULE_STATE_LOG" "$PREBOOT_MODULE_LOG"; do
    [ -f "$log_file" ] || continue
    {
      printf '\n### %s tail\n\n```text\n' "$(basename "$log_file")"
      tail -n 100 "$log_file"
      printf '\n```\n'
    } >> "$REPORT"
    while IFS= read -r line_text; do
      annotate notice "GKUI module diagnostic" "$(printf '%s' "$line_text" | cut -c1-300)"
    done < <(tail -n 40 "$log_file")
  done
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
}

[ -x "$ADB" ] || fail "adb executable not found: $ADB"
[ -n "$SDK_ROOT" ] || fail 'ANDROID_HOME / ANDROID_SDK_ROOT is unset'
command -v gh >/dev/null 2>&1 || fail 'GitHub CLI (gh) is unavailable'
export GH_TOKEN="${GH_TOKEN:?GH_TOKEN is required to download pinned release assets}"

{
  echo '## Build the real module ZIP'
  echo
  echo 'Release assets are downloaded according to apps.yaml; build.sh verifies their recorded digests, APK metadata, package IDs, and signing certificates before packaging.'
  echo
} >> "$REPORT"

# Keep each download isolated, then copy into build.sh's expected flat APK directory.
# This also catches a manifest that reuses an asset filename for different releases.
PHASE=download-release-assets
while IFS=$'\t' read -r app_id app_name package stock_package repo upstream license source_url tag asset sha signer version_code install_as mode confidence enabled; do
  [ -n "$app_id" ] || continue
  [ "$enabled" = true ] || continue
  app_download="$DOWNLOAD_DIR/$app_id"
  mkdir -p "$app_download"
  printf 'Downloading %s (%s @ %s)\n' "$app_id" "$repo" "$tag"
  gh release download "$tag" --repo "$repo" --pattern "$asset" --dir "$app_download"
  [ -f "$app_download/$asset" ] || fail "release asset missing after download: $repo@$tag/$asset"
  if [ -e "$APK_DIR/$asset" ]; then
    fail "duplicate release asset filename in apps.yaml: $asset"
  fi
  cp "$app_download/$asset" "$APK_DIR/$asset"
done < <(bash "$ROOT/build.sh" --emit-tsv)

PHASE=build-and-preflight-real-module
if ! APK_DIR="$APK_DIR" DIST_DIR="$DIST_DIR" \
     AAPT="$SDK_ROOT/build-tools/36.0.0/aapt" \
     APKSIGNER="$SDK_ROOT/build-tools/36.0.0/apksigner" \
     VERSION=gkui-avd-api31 VERSION_CODE="$(date -u +%y%m%d%H)" \
     bash "$ROOT/build.sh" --strict > "$BUILD_LOG" 2>&1; then
  tail -n 100 "$BUILD_LOG" >&2 || true
  fail 'build.sh --strict failed; see the build log artifact'
fi

MODULE_ZIP="$DIST_DIR/GKUI-Pack-gkui-avd-api31.zip"
[ -s "$MODULE_ZIP" ] || fail "normal module ZIP was not produced: $MODULE_ZIP"
ZIP_SHA256="$(sha256sum "$MODULE_ZIP" | awk '{print $1}')"
printf -- '- Built normal-variant ZIP: `%s`\n- ZIP SHA-256: `%s`\n\n' \
  "$(basename "$MODULE_ZIP")" "$ZIP_SHA256" >> "$REPORT"

# Use the exact rendered manifest in the ZIP as the acceptance set: entries that
# build.sh intentionally excludes must not be mistaken for installed modules.
PHASE=inspect-rendered-module-manifest
python3 - "$MODULE_ZIP" "$RUNNER_TEMP/gkui-module-expected.tsv" <<'PY'
import re, sys, zipfile
zip_path, out_path = sys.argv[1:]
with zipfile.ZipFile(zip_path) as z:
    text = z.read("customize.sh").decode("utf-8")
m = re.search(r'APP_ENTRIES="\n(.*?)\n"', text, re.S)
if not m:
    raise SystemExit("rendered customize.sh does not contain APP_ENTRIES")
rows = [line.strip() for line in m.group(1).splitlines() if line.strip()]
if not rows:
    raise SystemExit("rendered module has an empty APP_ENTRIES manifest")
with open(out_path, "w", encoding="utf-8") as f:
    for row in rows:
        cells = row.split("|")
        if len(cells) != 3:
            raise SystemExit("malformed rendered APP_ENTRIES row: " + row)
        package, name, digest = cells
        if not re.fullmatch(r"[0-9a-f]{64}", digest):
            raise SystemExit("invalid APK digest in rendered module: " + name)
        f.write("\t".join(cells) + "\n")
print("Rendered module entries:", len(rows))
PY
ENTRY_COUNT="$(wc -l < "$RUNNER_TEMP/gkui-module-expected.tsv" | tr -d ' ')"
[ "$ENTRY_COUNT" -gt 0 ] || fail 'the built module contains no installable APK entries'
printf -- '- Rendered APK entries: **%s**\n\n' "$ENTRY_COUNT" >> "$REPORT"

{
  echo '## Install through Magisk and reboot'
  echo
  echo 'The module is transferred to the disposable emulator and installed through Magisk CLI (`--install-module`), not by manually copying module files.'
  echo
} >> "$REPORT"

locate_magisk_cli() {
  local candidate
  for candidate in \
    /data/adb/magisk/magisk /data/adb/magisk/magisk64 /data/adb/magisk/magisk32 \
    /sbin/magisk /sbin/.magisk/magisk /debug_ramdisk/magisk /debug_ramdisk/.magisk/magisk \
    /data/user/0/com.topjohnwu.magisk/install/magisk \
    /data/user_de/0/com.topjohnwu.magisk/install/magisk; do
    if device_root test -x "$candidate" >/dev/null 2>&1; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# The ramdisk patch provides su but does not initialize the full live module
# runtime. Run Magisk's own pinned AVD setup script used for module development.
PHASE=initialize-official-magisk-avd-runtime
ensure_adb_root || fail "Android emulator adbd did not provide root for Magisk runtime setup: $(cat "$ADB_ROOT_LOG" 2>/dev/null)"
MAGISK_APK="${MAGISK_APK:?parent AVD probe must provide the checksum-verified Magisk APK}"
[ -s "$MAGISK_APK" ] || fail "Magisk APK is missing: $MAGISK_APK"
MAGISK_SOURCE_COMMIT=0972f67d97f9b6302b67c5171283330c74114b4a
MAGISK_SOURCE="$RUNNER_TEMP/Magisk-v31.1-source"
RUNTIME_DIR="$RUNNER_TEMP/magisk-avd-runtime"
mkdir -p "$RUNTIME_DIR"
git init "$MAGISK_SOURCE" >/dev/null
git -C "$MAGISK_SOURCE" remote add origin https://github.com/topjohnwu/Magisk.git
git -C "$MAGISK_SOURCE" fetch --depth=1 origin "$MAGISK_SOURCE_COMMIT"
git -C "$MAGISK_SOURCE" checkout --detach FETCH_HEAD >/dev/null
cp "$MAGISK_SOURCE/scripts/avd_setup.sh" "$RUNTIME_DIR/avd_setup.sh"
AVD_ABI="$("$ADB" shell getprop ro.product.cpu.abi | tr -d '\r')"
python3 - "$MAGISK_APK" "$AVD_ABI" "$RUNTIME_DIR" <<'PY'
from pathlib import Path
import sys, zipfile
apk, abi, out_dir = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
abi32 = {"arm64-v8a": "armeabi-v7a", "x86_64": "x86"}.get(abi)
if abi not in ("x86", "x86_64", "armeabi-v7a", "arm64-v8a"):
    raise SystemExit("Unsupported Magisk AVD ABI: " + abi)
with zipfile.ZipFile(apk) as z:
    names = z.namelist()
    for entry in names:
        prefix = "lib/" + abi + "/"
        base = Path(entry).name
        if entry.startswith(prefix) and base.startswith("lib") and base.endswith(".so"):
            (out_dir / base[3:-3]).write_bytes(z.read(entry))
    if abi32:
        entry = "lib/" + abi32 + "/libmagisk.so"
        if entry in names:
            (out_dir / "magisk32").write_bytes(z.read(entry))
required = ("magisk", "magiskpolicy", "magiskboot", "magiskinit", "busybox")
missing = [name for name in required if not (out_dir / name).is_file()]
if missing:
    raise SystemExit("Magisk APK is missing runtime binaries for " + abi + ": " + ", ".join(missing))
print("Extracted Magisk AVD runtime binaries for", abi)
PY
chmod 0755 "$RUNTIME_DIR"/*
mapfile -t RUNTIME_FILES < <(find "$RUNTIME_DIR" -maxdepth 1 -type f -print | sort)
# The pinned ramdisk helper leaves /data/local/tmp/magisk as a directory;
# avd_setup.sh requires a regular file at that exact path for the Magisk binary.
device_root rm -rf /data/local/tmp/magisk
RUNTIME_PUSH_LOG="$RUNNER_TEMP/magisk-runtime-push-api31.log"
if ! "$ADB" push "${RUNTIME_FILES[@]}" /data/local/tmp/ >"$RUNTIME_PUSH_LOG" 2>&1; then
  while IFS= read -r line; do annotate error "Magisk runtime push" "$line"; done < "$RUNTIME_PUSH_LOG"
  fail 'adb could not push official Magisk runtime files to /data/local/tmp'
fi
if ! "$ADB" push "$MAGISK_APK" /data/local/tmp/magisk.apk >"$RUNTIME_PUSH_LOG" 2>&1; then
  while IFS= read -r line; do annotate error "Magisk APK push" "$line"; done < "$RUNTIME_PUSH_LOG"
  fail 'adb could not push the verified Magisk APK to /data/local/tmp'
fi
if ! timeout 180 "$ADB" shell sh /data/local/tmp/avd_setup.sh > "$MAGISK_SETUP_LOG" 2>&1; then
  tail -n 120 "$MAGISK_SETUP_LOG" >&2 || true
  fail 'official Magisk scripts/avd_setup.sh failed to initialize the module runtime'
fi
booted=no
for _ in $(seq 1 120); do
  if [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
    booted=yes
    break
  fi
  sleep 1
done
[ "$booted" = yes ] || fail 'AVD did not finish startup after official Magisk runtime setup'
echo '[module probe] initial official Magisk runtime setup completed'
ROOT_PROBE="$(timeout 30 "$ADB" shell id 2>&1 | tr -d '\r' || true)"
printf '%s' "$ROOT_PROBE" | grep -q 'uid=0(root)' \
  || fail "Magisk root check failed after official AVD setup: $ROOT_PROBE"
device_root test -f /data/adb/magisk/util_functions.sh >/dev/null 2>&1 \
  || fail 'official Magisk AVD setup completed but util_functions.sh was not installed'
printf -- '- Official Magisk v31.1 AVD runtime initialized using pinned avd_setup.sh; util_functions.sh is installed.\n' >> "$REPORT"

PHASE=locate-magisk-installer-cli
MAGISK_CLI="$(locate_magisk_cli || true)"
if [ -z "$MAGISK_CLI" ]; then
  PHASE=initialize-magisk-manager
  : > "$MANAGER_LOG"
  {
    echo '--- Magisk manager package ---'
    "$ADB" shell pm path com.topjohnwu.magisk 2>&1
    echo '--- /data/adb ---'
    device_root ls -la /data/adb 2>&1
    echo '--- /data/adb/magisk ---'
    device_root ls -la /data/adb/magisk 2>&1
    echo '--- Launch manager with Android intent ---'
    "$ADB" shell am start -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p com.topjohnwu.magisk 2>&1
    echo '--- Launch manager with monkey ---'
    "$ADB" shell monkey -p com.topjohnwu.magisk 1 2>&1
  } > "$MANAGER_LOG" || true
  for _ in $(seq 1 30); do
    MAGISK_CLI="$(locate_magisk_cli || true)"
    [ -n "$MAGISK_CLI" ] && break
    sleep 1
  done
fi
MAGISK_INSTALL_METHOD=magisk-cli
if [ -z "$MAGISK_CLI" ]; then
  device_root test -f /data/adb/magisk/util_functions.sh >/dev/null 2>&1 \
    || fail 'Magisk CLI is unavailable and /data/adb/magisk/util_functions.sh is missing'
  MAGISK_INSTALL_METHOD=update-binary
  printf -- '- Installer method: direct Magisk update-binary entry point (util_functions.sh present; Magisk CLI unavailable).\n' >> "$REPORT"
else
  device_root test -x "$MAGISK_CLI" >/dev/null 2>&1 \
    || fail "Magisk module installer CLI is not executable: $MAGISK_CLI"
  printf -- '- Magisk CLI: `%s`\n' "$MAGISK_CLI" >> "$REPORT"
  MAGISK_CLI_VERSION="$(device_root "$MAGISK_CLI" -v 2>&1 | tr -d '\r')" \
    || fail "Magisk CLI at $MAGISK_CLI did not run: $MAGISK_CLI_VERSION"
  printf -- '- Magisk CLI version: `%s`\n' "$MAGISK_CLI_VERSION" >> "$REPORT"
fi
echo '[module probe] Magisk installer CLI is ready'

PHASE=push-and-install-module
echo "[module probe] install method=$MAGISK_INSTALL_METHOD cli=${MAGISK_CLI:-unavailable}"
echo '[module probe] pushing module ZIP'
"$ADB" push "$MODULE_ZIP" "$DEVICE_ZIP" >/dev/null
echo '[module probe] invoking Magisk installer'
if [ "$MAGISK_INSTALL_METHOD" = magisk-cli ]; then
  if ! timeout 300 "$ADB" shell "$MAGISK_CLI" --install-module "$DEVICE_ZIP" > "$INSTALL_LOG" 2>&1; then
    tail -n 120 "$INSTALL_LOG" >&2 || true
    fail 'Magisk --install-module failed; see the installer log artifact'
  fi
else
  UPDATE_BINARY="$RUNNER_TEMP/gkui-update-binary"
  unzip -p "$MODULE_ZIP" META-INF/com/google/android/update-binary > "$UPDATE_BINARY" \
    || fail 'module ZIP is missing its Magisk update-binary installer'
  chmod 0755 "$UPDATE_BINARY"
  DEVICE_UPDATE_BINARY=/data/local/tmp/gkui-update-binary
  "$ADB" push "$UPDATE_BINARY" "$DEVICE_UPDATE_BINARY" >/dev/null
  device_root chmod 0755 "$DEVICE_UPDATE_BINARY"
  if ! timeout 300 "$ADB" shell sh "$DEVICE_UPDATE_BINARY" 3 1 "$DEVICE_ZIP" > "$INSTALL_LOG" 2>&1; then
    tail -n 120 "$INSTALL_LOG" >&2 || true
    fail 'Magisk update-binary installation failed; see the installer log artifact'
  fi
  "$ADB" shell rm -f "$DEVICE_UPDATE_BINARY" >/dev/null 2>&1 || true
fi
echo '[module probe] Magisk installer exited successfully'

PHASE=confirm-module-staged
INSTALL_TARGET="$(device_root sh -c "test -f /data/adb/modules_update/$MODULE_ID/module.prop && echo modules_update || test -f /data/adb/modules/$MODULE_ID/module.prop && echo modules || true" \
  | tr -d '\r')"
[ -n "$INSTALL_TARGET" ] || {
  tail -n 120 "$INSTALL_LOG" >&2 || true
  fail "Magisk installer returned success but $MODULE_ID was not staged"
}
printf -- '- Magisk installer staged the module in `/data/adb/%s/%s`.\n' "$INSTALL_TARGET" "$MODULE_ID" >> "$REPORT"
{
  echo "install_target=$INSTALL_TARGET"
  echo "--- module files before reboot ---"
  device_root ls -laR "/data/adb/$INSTALL_TARGET/$MODULE_ID" 2>&1 || true
  echo "--- staged module.prop ---"
  device_root cat "/data/adb/$INSTALL_TARGET/$MODULE_ID/module.prop" 2>&1 || true
  echo "--- staged APK entry count ---"
  APK_COUNT="$(device_root find "/data/adb/$INSTALL_TARGET/$MODULE_ID/system/app" -type f -name '*.apk' 2>&1 | wc -l || true)"
  echo "staged_apk_count=$APK_COUNT"
  echo "--- staged install log ---"
  device_root tail -n 80 "/data/adb/$INSTALL_TARGET/$MODULE_ID/install.log" 2>&1 || true
} > "$PREBOOT_MODULE_LOG" 2>&1
echo '[module probe] pre-reboot module snapshot captured'

"$ADB" shell rm -f "$DEVICE_ZIP" >/dev/null 2>&1 || true
PHASE=reboot-and-boot-completion
"$ADB" reboot
if ! timeout 180 "$ADB" wait-for-device; then
  fail 'ADB did not reconnect after rebooting the module-enabled AVD'
fi
booted=no
for _ in $(seq 1 180); do
  if [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
    booted=yes
    break
  fi
  sleep 2
done
[ "$booted" = yes ] || fail 'module-enabled API 31 AVD did not reach sys.boot_completed'
echo '[module probe] device reboot completed'

# The ramdisk patch provides root, but this API 31 AVD does not automatically
# execute Magisk's full module boot lifecycle on the reboot above. Replay the
# official Magisk AVD test setup after reboot so pending modules_update entries
# are activated through Magisk's own --post-fs-data / --service sequence.
PHASE=replay-official-magisk-avd-module-startup
ensure_adb_root || fail "adbd root unavailable before official Magisk startup replay: $(cat "$ADB_ROOT_LOG" 2>/dev/null)"
if ! timeout 180 "$ADB" shell sh /data/local/tmp/avd_setup.sh >> "$MAGISK_SETUP_LOG" 2>&1; then
  tail -n 120 "$MAGISK_SETUP_LOG" >&2 || true
  fail 'official Magisk AVD setup failed while activating the module after reboot'
fi
echo '[module probe] official Magisk startup sequence returned'
framework_ready=no
for _ in $(seq 1 90); do
  ZYGOTE_STATE="$("$ADB" shell getprop init.svc.zygote 2>/dev/null | tr -d '\r')"
  SETTINGS_PATH="$("$ADB" shell pm path com.android.settings 2>/dev/null | tr -d '\r')"
  if [ "$ZYGOTE_STATE" = running ] && printf '%s' "$SETTINGS_PATH" | grep -q '^package:'; then
    framework_ready=yes
    break
  fi
  sleep 1
done
[ "$framework_ready" = yes ] \
  || fail "Android framework was not ready after official Magisk AVD startup (zygote=$ZYGOTE_STATE settings=$SETTINGS_PATH)"
printf -- '- Device rebooted; official Magisk AVD startup sequence processed pending module updates and PackageManager is responsive.\\n' >> "$REPORT"
echo '[module probe] Android framework is responsive after Magisk startup'

PHASE=verify-post-reboot-magisk-root
ensure_adb_root || fail "adbd root unavailable after module reboot: $(cat "$ADB_ROOT_LOG" 2>/dev/null)"
ROOT_PROBE="$(timeout 30 "$ADB" shell id 2>&1 | tr -d '\r' || true)"
printf -- '- Post-reboot Magisk runtime root probe: `%s`\n\n' "$ROOT_PROBE" >> "$REPORT"
printf '%s' "$ROOT_PROBE" | grep -q 'uid=0(root)' \
  || fail "Magisk root was not available after module reboot: $ROOT_PROBE"

PHASE=verify-module-active
echo '[module probe] checking activated module directory'
ACTIVE_DIR="/data/adb/modules/$MODULE_ID"
if device_root test -f "$ACTIVE_DIR/module.prop" && ! device_root test -f "$ACTIVE_DIR/disable"; then
  ACTIVE_STATE=active
else
  ACTIVE_STATE=inactive
fi
if [ "$ACTIVE_STATE" != active ]; then
  {
    echo "--- pre-reboot module state ---"
    cat "$PREBOOT_MODULE_LOG" 2>/dev/null || true
    echo "--- module directories ---"
    device_root ls -la /data/adb/modules /data/adb/modules_update 2>&1 || true
    echo "--- module directory listing ---"
    device_root ls -laR "/data/adb/modules/$MODULE_ID" "/data/adb/modules_update/$MODULE_ID" 2>&1 || true
    for module_dir in "/data/adb/modules/$MODULE_ID" "/data/adb/modules_update/$MODULE_ID"; do
      for marker in module.prop disable remove .boot_flag keep-stock install.log last_boot.log; do
        if device_root test -f "$module_dir/$marker"; then
          echo "--- $module_dir/$marker ---"
          device_root cat "$module_dir/$marker" 2>&1 || true
        fi
      done
    done
    echo "--- Magisk log ---"
    device_root tail -n 120 /data/adb/magisk.log 2>&1 || true
    echo "--- Magisk-related logcat ---"
    device_root logcat -d 2>&1 | grep -i magisk | tail -n 100 || true
  } > "$MODULE_STATE_LOG" 2>&1
  MODULE_STATE_SUMMARY="$(
    for module_dir in "$ACTIVE_DIR" "/data/adb/modules_update/$MODULE_ID"; do
      echo "module-dir=$module_dir"
      device_root ls -ld "$module_dir" 2>&1 || true
      for marker in module.prop disable remove .boot_flag last_boot.log install.log; do
        if device_root test -f "$module_dir/$marker"; then
          echo "--- $module_dir/$marker"
          device_root head -n 8 "$module_dir/$marker" 2>&1 || true
        else
          [ "$marker" = module.prop ] && echo "missing=$module_dir/$marker"
        fi
      done
      device_root find "$module_dir" -maxdepth 4 -type f 2>&1 | head -n 30 || true
    done | tr '\r\n' ' ' | cut -c1-1800
  )"
  annotate error "Module state summary" "${MODULE_STATE_SUMMARY:-no module state output}"
  fail "module did not become active after reboot (state=$ACTIVE_STATE)"
fi

{
  echo '## Mounted APK and PackageManager verification'
  echo
  echo '| Package | Module APK digest | PackageManager path | Result |'
  echo '|---|---|---|---|'
} >> "$REPORT"

PHASE=verify-mounted-apks-and-package-manager
while IFS=$'\t' read -r package name expected_sha; do
  module_apk="$ACTIVE_DIR/system/app/$name/$name.apk"
  module_sha="$(device_root sha256sum "$module_apk" 2>/dev/null | awk '{print $1}' | tr -d '\r')"
  [ "$module_sha" = "$expected_sha" ] \
    || fail "installed module APK checksum mismatch for $package (expected $expected_sha, got $module_sha)"
  package_path="$("$ADB" shell pm path "$package" 2>&1 | tr -d '\r')"
  printf '%s\n' "$package_path" | grep -Fq "/system/app/$name/$name.apk" \
    || fail "PackageManager did not register $package from the module mount: $package_path"
  printf '| `%s` | `%s` | `%s` | PASS |\n' \
    "$package" "$module_sha" "$package_path" >> "$REPORT"
done < "$RUNNER_TEMP/gkui-module-expected.tsv"

printf '\n**PASS:** Magisk installed the rendered GKUI-Pack module; after a device reboot and the official Magisk AVD startup sequence, the module became active and PackageManager resolved all %s module APK(s) from `/system/app`.\n\n' \
  "$ENTRY_COUNT" >> "$REPORT"
printf 'Scope: normal GKUI-Pack module ZIP only; API 31 x86_64 disposable AVD. This is not a privileged-variant, API 36, real-device, telephony-functionality, or user-data migration test.\n' >> "$REPORT"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
fi
cat "$REPORT"
