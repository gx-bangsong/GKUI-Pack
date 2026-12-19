#!/usr/bin/env bash
# Disposable GHA Android emulator probe for the standalone gx-bangsong APK releases.
# This validates package metadata and user-app installation only; it does not test Magisk.
set -euo pipefail

API_LEVEL="${1:?usage: gha-emulator-probe.sh <API-level>}"
case "$API_LEVEL" in
  31|36) ;;
  *) printf 'Unsupported probe API level: %s\n' "$API_LEVEL" >&2; exit 2 ;;
esac

SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK_ROOT" ] || { echo 'ANDROID_HOME / ANDROID_SDK_ROOT is unset' >&2; exit 2; }
RUNNER_TEMP="${RUNNER_TEMP:-$(mktemp -d)}"
APK_DIR="$RUNNER_TEMP/gkui-standalone-apks"
REPORT="$RUNNER_TEMP/standalone-apk-probe-api-${API_LEVEL}.md"
EMULATOR_LOG="$RUNNER_TEMP/emulator-api-${API_LEVEL}.log"
mkdir -p "$APK_DIR"
AAPT="$SDK_ROOT/build-tools/36.0.0/aapt"
APKSIGNER="$SDK_ROOT/build-tools/36.0.0/apksigner"
EMULATOR="$SDK_ROOT/emulator/emulator"
ADB="$SDK_ROOT/platform-tools/adb"
AVDMANAGER="$SDK_ROOT/cmdline-tools/latest/bin/avdmanager"
AVD_NAME="gkui-api-${API_LEVEL}"
ANDROID_AVD_HOME="$HOME/.android/avd"
EMULATOR_PID=''
export ANDROID_AVD_HOME

safe_annotation() {
  local level="$1" title="$2" message="$3"
  message="$(printf '%s' "$message" | tr -cd '[:alnum:] .,:_=/+-')"
  printf '::%s title=%s::%s\n' "$level" "$title" "$message"
}

on_error() {
  local rc="$1" line="$2" command="$3"
  safe_annotation error "GHA emulator probe" "API $API_LEVEL rc=$rc at line $line command=$command"
  return "$rc"
}
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

finish() {
  rc=$?
  if [ -n "$EMULATOR_PID" ]; then
    kill "$EMULATOR_PID" >/dev/null 2>&1 || true
    wait "$EMULATOR_PID" >/dev/null 2>&1 || true
  fi
  if [ -f "$EMULATOR_LOG" ]; then
    printf '\n--- emulator log tail (API %s, exit %s) ---\n' "$API_LEVEL" "$rc" >&2
    tail -n 120 "$EMULATOR_LOG" >&2 || true
    if [ "$rc" -ne 0 ]; then
      while IFS= read -r line; do
        safe_annotation notice "emulator log API $API_LEVEL" "$line"
      done < <(tail -n 40 "$EMULATOR_LOG")
      if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
        {
          printf '\n### Emulator diagnostic tail (API %s)\n\n```text\n' "$API_LEVEL"
          tail -n 80 "$EMULATOR_LOG" | tr -cd '[:alnum:] .,:_=/+-\n'
          printf '\n```\n'
        } >> "$GITHUB_STEP_SUMMARY"
      fi
    fi
  fi
  exit "$rc"
}
trap finish EXIT

for tool in "$AAPT" "$APKSIGNER" "$EMULATOR" "$ADB" "$AVDMANAGER"; do
  [ -x "$tool" ] || { printf 'Missing Android tool: %s\n' "$tool" >&2; exit 2; }
done

printf 'Creating API %s AVD\n' "$API_LEVEL"
if [ -e /dev/kvm ]; then
  sudo chmod 666 /dev/kvm
fi
mkdir -p "$ANDROID_AVD_HOME"
printf 'no\n' | "$AVDMANAGER" create avd --force --name "$AVD_NAME" \
  --package "system-images;android-${API_LEVEL};google_apis;x86_64" > "$RUNNER_TEMP/avd-create.log" 2>&1 || {
  cat "$RUNNER_TEMP/avd-create.log" >&2
  exit 1
}
if [ ! -f "$ANDROID_AVD_HOME/$AVD_NAME.ini" ]; then
  cat "$RUNNER_TEMP/avd-create.log" >&2
  safe_annotation error "GHA emulator probe" "avdmanager exited successfully but did not create $AVD_NAME.ini"
  while IFS= read -r line; do
    safe_annotation notice "avdmanager API $API_LEVEL" "$line"
  done < "$RUNNER_TEMP/avd-create.log"
  exit 1
fi
"$EMULATOR" -avd "$AVD_NAME" -no-window -no-snapshot -noaudio -no-boot-anim \
  -gpu swiftshader_indirect -accel auto > "$EMULATOR_LOG" 2>&1 &
EMULATOR_PID=$!
if ! timeout 120 "$ADB" wait-for-device; then
  safe_annotation error "GHA emulator probe" "API $API_LEVEL adb wait-for-device timeout after 120 seconds"
  echo "adb did not connect to Android API $API_LEVEL emulator within 120 seconds" >&2
  exit 1
fi
booted=no
for _ in $(seq 1 180); do
  if [ "$("$ADB" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ]; then
    booted=yes
    break
  fi
  sleep 2
done
[ "$booted" = yes ] || { echo "Android API $API_LEVEL emulator did not finish booting" >&2; exit 1; }
"$ADB" shell settings put global window_animation_scale 0
"$ADB" shell settings put global transition_animation_scale 0
"$ADB" shell settings put global animator_duration_scale 0

: > "$REPORT"
printf '# Standalone APK emulator probe (API %s)\n\n' "$API_LEVEL" >> "$REPORT"
printf '| App | Release | APK package | versionCode | min / target SDK | signer SHA-256 | install |\n' >> "$REPORT"
printf '|---|---|---|---:|---:|---|---|\n' >> "$REPORT"

while IFS='|' read -r app repo tag asset sha expected stock <&3; do
  [ -n "$app" ] || continue
  download_log="$RUNNER_TEMP/release-download-$app.log"
  download_ok=no
  for attempt in 1 2 3; do
    if gh release download "$tag" --repo "gx-bangsong/$repo" --pattern "$asset" --dir "$APK_DIR" >"$download_log" 2>&1; then
      download_ok=yes
      break
    fi
    sleep "$attempt"
  done
  if [ "$download_ok" != yes ]; then
    safe_annotation error "Release asset download" "app=$app repo=$repo tag=$tag asset=$asset failed after 3 attempts"
    while IFS= read -r line; do safe_annotation notice "Release download error $app" "$line"; done < "$download_log"
    exit 1
  fi
  apk="$APK_DIR/$asset"
  if ! printf '%s  %s\n' "$sha" "$apk" | sha256sum --check >"$RUNNER_TEMP/hash-$app.log" 2>&1; then
    safe_annotation error "APK asset digest" "API $API_LEVEL app=$app expectedSHA256=$sha result=$(cat "$RUNNER_TEMP/hash-$app.log")"
    exit 1
  fi
  badging="$("$AAPT" dump badging "$apk")" || {
    safe_annotation error "APK metadata" "API $API_LEVEL app=$app aapt dump badging failed"
    exit 1
  }
  xmltree="$("$AAPT" dump xmltree "$apk" AndroidManifest.xml)" || {
    safe_annotation error "APK manifest" "API $API_LEVEL app=$app aapt dump xmltree failed"
    exit 1
  }
  certs="$("$APKSIGNER" verify --print-certs "$apk")" || {
    safe_annotation error "APK signature" "API $API_LEVEL app=$app apksigner verification failed"
    exit 1
  }
  metadata="$(python3 - "$badging" "$certs" <<'PY'
import re, sys
badging, certs = sys.argv[1:]
package = re.search(r"^package: name='([^']+)' versionCode='([^']*)' versionName='([^']*)'", badging, re.M)
minimum = re.search(r"^sdkVersion:'([^']+)'", badging, re.M)
target = re.search(r"^targetSdkVersion:'([^']+)'", badging, re.M)
signer = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F:]+)", certs)
if not package or not signer:
    raise SystemExit("Could not extract compiled APK package/version/signer metadata")
print("|".join((package.group(1), package.group(2), package.group(3),
               minimum.group(1) if minimum else "unknown",
               target.group(1) if target else "unknown",
               signer.group(1).replace(":", "").lower())))
PY
  )"
  IFS='|' read -r package version_code version_name min_sdk target_sdk signer_sha <<< "$metadata"
  if [ "$expected" != auto ] && [ "$package" != "$expected" ]; then
    printf 'Expected %s for %s, got %s\n' "$expected" "$app" "$package" >&2
    exit 1
  fi
  if [ "$package" = "$stock" ]; then
    printf '%s resolves to stock package %s, not an independent standalone package\n' "$app" "$stock" >&2
    exit 1
  fi
  if printf '%s\n' "$xmltree" | grep -q 'android:sharedUserId'; then
    printf '%s declares sharedUserId; this is not an independent APK\n' "$app" >&2
    exit 1
  fi
  stock_present=no
  if "$ADB" shell pm list packages | tr -d '\r' | grep -Fxq "package:$stock"; then
    stock_present=yes
  fi
  prior_path="$("$ADB" shell pm path "$package" 2>/dev/null | tr -d '\r' || true)"
  prior_version=none
  if [ -n "$prior_path" ]; then
    prior_dump="$("$ADB" shell dumpsys package "$package" 2>/dev/null | tr -d '\r' || true)"
    prior_version="$(printf '%s\n' "$prior_dump" | sed -nE 's/.*versionCode=([0-9]+).*/\1/p' | head -n 1)"
    [ -n "$prior_version" ] || prior_version=unknown
  fi
  privileged_hits="$(python3 - "$badging" <<'PY'
import re, sys
badging = sys.argv[1]
requested = set(re.findall(r"^uses-permission(?:-sdk-[0-9]+)?: name='([^']+)'", badging, re.M))
advisory = {
    "android.permission.WRITE_SECURE_SETTINGS", "android.permission.DEVICE_POWER",
    "android.permission.REBOOT", "android.permission.SHUTDOWN", "android.permission.MASTER_CLEAR",
    "android.permission.MODIFY_PHONE_STATE", "android.permission.READ_PRIVILEGED_PHONE_STATE",
    "android.permission.MANAGE_USERS", "android.permission.INSTALL_PACKAGES",
    "android.permission.DELETE_PACKAGES", "android.permission.MOUNT_UNMOUNT_FILESYSTEMS",
    "android.permission.WRITE_MEDIA_STORAGE", "android.permission.STATUS_BAR",
    "android.permission.CHANGE_CONFIGURATION", "android.permission.MANAGE_APP_OPS_MODES",
    "android.permission.ACCESS_SURFACE_FLINGER", "android.permission.CAPTURE_AUDIO_OUTPUT",
    "android.permission.LOCAL_MAC_ADDRESS",
}
print(",".join(sorted(requested & advisory)) or "none")
PY
  )"
  install_result=PASS
  if [ "$API_LEVEL" -lt "$min_sdk" ]; then
    install_result="SKIP_MIN_SDK_$min_sdk"
  else
    install_log="$("$ADB" install -r "$apk" 2>&1)" || {
      safe_annotation error "APK install failed" "API $API_LEVEL app=$app package=$package minSDK=$min_sdk installResult=$install_log"
      printf '%s\n' "$install_log" >&2
      exit 1
    }
    package_path="$("$ADB" shell pm path "$package" 2>&1 | tr -d '\r')"
    printf '%s\n' "$package_path" | grep -Fq 'package:/data/app/' || {
      safe_annotation error "APK install path" "API $API_LEVEL app=$app package=$package pmPath=$package_path"
      exit 1
    }
  fi
  printf '| %s | %s | `%s` | %s (`%s`) | %s / %s | `%s` | %s (stock %s) |\n' \
    "$app" "$tag" "$package" "$version_code" "$version_name" \
    "$min_sdk" "$target_sdk" "$signer_sha" "$install_result" "$stock_present" >> "$REPORT"
  safe_annotation notice "APK install probe" \
    "API $API_LEVEL app=$app package=$package versionCode=$version_code versionName=$version_name minSDK=$min_sdk targetSDK=$target_sdk signerSHA256=$signer_sha stock=$stock_present priorVersion=$prior_version privilegedHits=$privileged_hits install=$install_result"
done 3<<'APPS'
calendar|GKUICalendar|v20261217.7742|GKUICalendar-standalone-20261217.7742.apk|efbbb5c7914fa98e07398de51d8fc1c08d1ab5e41b4e96351ba8e9da995d5d7f|auto|org.lineageos.etar
gallery|GKUIPhotos|v20261210.709|Glimpse-standalone-20261210.709.apk|3953d81bbde47452597fc79742e0e67fb012204ef094b7a65eb5731c5efbcd84|auto|org.lineageos.glimpse
calculator|GKUICalculator|v20261215.2426|ExactCalculator-standalone-20261215.2426.apk|4aa19bbdb72129aa9b6f2e94e7fe576b456772290e800b1dd3ed72438db313f2|auto|com.android.calculator2
clock|android_packages_apps_DeskClock|v20261209.11533|DeskClock-standalone-20261209.11533.apk|d229c68b082b016502a3f0a1eea568db8b10a953b2451ecc3051b29081a0f049|auto|com.android.deskclock
recorder|GKUIRecorder|v20261206.505|Recorder-standalone-20261206.505.apk|3e458adb4da88d3d82d2e4d0240bca9a78ad0dbd14b8f1ed65484f03280b9207|auto|org.lineageos.recorder
dialer|GKUIDialer|v23.10|release-dialer-23.10.apk|63d5b06299ab84d8994000681b28766201a9cc875915901664014da2fff8da88|com.gkui.dialer|com.android.dialer
contacts|GKUIContacts|v1.7.41|release-contacts-1.7.41.apk|9abab65880bcb48238c5ea5993f5461af8b9a7733537d3500e2b54bb58669558|com.gkui.contacts|com.android.contacts
sms|GKUIMessage|v1.0.46|release-sms-1.0.46.apk|eb9b47e7bd98436e03123448a47fc8d719d216c8d3f64d4d0d0d18064ecb80b4|com.gkui.messaging|com.android.messaging
APPS

cat "$REPORT" >> "$GITHUB_STEP_SUMMARY"
printf 'Probe report: %s\n' "$REPORT"
