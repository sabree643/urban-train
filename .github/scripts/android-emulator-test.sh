#!/usr/bin/env bash
set -Eeuo pipefail

cd "${GITHUB_WORKSPACE:-.}"

echo "=== Waiting for an online Android emulator ==="
serial=""
booted=0

for attempt in $(seq 1 120); do
  serial="$(adb devices | awk '$1 ~ /^emulator-[0-9]+$/ && $2 == "device" { print $1; exit }' || true)"

  if [[ -n "$serial" ]]; then
    state="$(adb -s "$serial" get-state 2>/dev/null || true)"
    if [[ "$state" == "device" ]]; then
      value="$(adb -s "$serial" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
      if [[ "$value" == "1" ]]; then
        booted=1
        break
      fi
    fi
  fi

  sleep 5
done

if [[ "$booted" -ne 1 ]]; then
  echo "ERROR: No fully booted emulator was detected within 600 seconds."
  adb devices -l || true
  if [[ -n "$serial" ]]; then
    adb -s "$serial" logcat -d -t 500 > emulator-logcat.txt || true
  fi
  exit 1
fi

echo "=== Connected emulator: $serial ==="
echo "=== Android details ==="
printf 'Android release: '
adb -s "$serial" shell getprop ro.build.version.release
printf 'Android SDK: '
adb -s "$serial" shell getprop ro.build.version.sdk
printf 'Device model: '
adb -s "$serial" shell getprop ro.product.model

echo "=== Package manager check ==="
adb -s "$serial" shell pm list packages | sed -n '1,20p'

echo "=== Capture diagnostics ==="
adb -s "$serial" logcat -d -t 500 > emulator-logcat.txt
adb -s "$serial" exec-out screencap -p > emulator-screenshot.png

test -s emulator-screenshot.png
test -s emulator-logcat.txt
echo "PASS: emulator booted, ADB commands worked, screenshot and logcat saved."
