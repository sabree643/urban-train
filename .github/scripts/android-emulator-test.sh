#!/usr/bin/env bash
set -Eeuo pipefail

OUT_DIR="${GITHUB_WORKSPACE:-.}"
cd "$OUT_DIR"

echo "=== ADB device list ==="
adb devices -l

echo "=== Wait for ADB device ==="
adb wait-for-device

echo "=== Wait for Android boot ==="
booted=0
for attempt in $(seq 1 90); do
  state="$(adb -e get-state 2>/dev/null || true)"
  if [[ "$state" == "device" ]]; then
    value="$(adb -e shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
    if [[ "$value" == "1" ]]; then
      booted=1
      break
    fi
  fi
  sleep 5
done

if [[ "$booted" -ne 1 ]]; then
  echo "ERROR: Android did not finish booting within 450 seconds."
  adb devices -l || true
  adb -e shell getprop || true
  adb -e logcat -d -t 500 > emulator-logcat.txt || true
  exit 1
fi

echo "=== Android details ==="
printf 'Android release: '
adb -e shell getprop ro.build.version.release
printf 'Android SDK: '
adb -e shell getprop ro.build.version.sdk
printf 'Device model: '
adb -e shell getprop ro.product.model

echo "=== Package manager check ==="
adb -e shell pm list packages | head -n 20

echo "=== Capture diagnostics ==="
adb -e logcat -d -t 500 > emulator-logcat.txt
adb -e exec-out screencap -p > emulator-screenshot.png

test -s emulator-screenshot.png
test -s emulator-logcat.txt
echo "PASS: emulator booted, ADB commands worked, screenshot and logcat saved."
