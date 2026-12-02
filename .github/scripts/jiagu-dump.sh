#!/usr/bin/env bash
set -Eeuo pipefail

echo "=== Wait for Android emulator ==="
adb wait-for-device

booted=0
for attempt in $(seq 1 120); do
  state="$(adb get-state 2>/dev/null || true)"
  if [[ "$state" == "device" ]]; then
    value="$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r' || true)"
    if [[ "$value" == "1" ]]; then
      booted=1
      break
    fi
  fi
  echo "Waiting for emulator boot: attempt $attempt/120"
  sleep 5
done

if [[ "$booted" -ne 1 ]]; then
  echo "ERROR: Android emulator did not finish booting."
  adb devices -l || true
  exit 1
fi
echo "Emulator boot complete."

if [[ ! -s target.apk ]]; then
  echo "ERROR: target.apk was not downloaded."
  exit 1
fi

echo "=== Install target APK ==="
adb install -r target.apk

echo "=== Install matching Frida server ==="
FRIDA_VERSION="$(python -c 'import frida; print(frida.__version__)')"
echo "Frida version: $FRIDA_VERSION"
curl --fail --location --retry 3 --output frida-server.xz "https://github.com/frida/frida/releases/download/${FRIDA_VERSION}/frida-server-${FRIDA_VERSION}-android-x86_64.xz"
xz --decompress --force frida-server.xz
chmod 755 frida-server

echo "=== Start Frida server ==="
adb root
adb wait-for-device
adb push frida-server /data/local/tmp/frida-server
adb shell chmod 755 /data/local/tmp/frida-server
adb shell '(/data/local/tmp/frida-server >/dev/null 2>&1 &)'

echo "=== Verify Frida connection ==="
frida-ps -U

echo "=== Prepare output directory ==="
mkdir -p dump_output
echo "Frida is ready. No DEX-dump command is configured yet.";
