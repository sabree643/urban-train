#!/usr/bin/env bash
set -uo pipefail

# ============================================================
# Dynamic workspace detection
# ============================================================
if [ -n "${GITHUB_WORKSPACE:-}" ]; then
  WORKSPACE="$GITHUB_WORKSPACE"
elif [ -d "/github/workspace" ] && [ -w "/github/workspace" ]; then
  WORKSPACE="/github/workspace"
else
  WORKSPACE="$(pwd)"
fi

if [ ! -w "$WORKSPACE" ]; then
  WORKSPACE="/tmp/workspace"
  mkdir -p "$WORKSPACE"
fi

OUTPUT_DIR="$WORKSPACE/dump_output/dynamic"
APK="$WORKSPACE/target.apk"

echo "=========================================="
echo "  WORKSPACE: $WORKSPACE"
echo "  OUTPUT_DIR: $OUTPUT_DIR"
echo "  APK: $APK"
echo "=========================================="

mkdir -p "$OUTPUT_DIR" || { echo "ERROR: Cannot create $OUTPUT_DIR"; exit 1; }

if [ ! -f "$APK" ]; then
  echo "ERROR: APK not found at $APK"
  echo "Current directory: $(pwd)"
  ls -la
  exit 1
fi

echo "=========================================="
echo "  DYNAMIC UNPACKING STARTED"
echo "=========================================="

get_package_name() {
  command -v aapt &> /dev/null || return 0
  aapt dump badging "$APK" 2>/dev/null | grep "package:" | sed -n "s/package: name='$[^']*$'.*/\1/p" || true
}

PKG="${PACKAGE_NAME:-$(get_package_name)}"
echo "Target package: $PKG"

[ -z "$PKG" ] && { echo "ERROR: Could not determine package name"; exit 1; }

wait_for_boot() {
  echo "Waiting for emulator..."
  adb wait-for-device || { echo "adb wait-for-device failed"; return 0; }
  
  local timeout=120 count=0
  while [ $count -lt $timeout ]; do
    if adb shell getprop sys.boot_completed 2>/dev/null | grep -q "1"; then
      echo "Emulator booted"
      adb shell input keyevent 82 2>/dev/null || true
      sleep 2
      return 0
    fi
    sleep 2
    count=$((count + 2))
  done
  echo "Boot timeout, continuing..."
  return 0
}

install_apk() {
  echo "Installing APK..."
  adb install -r -g "$APK" 2>&1 || adb install -r "$APK" 2>&1 || {
    echo "WARNING: Failed to install APK"
    return 0
  }
  echo "APK installed"
}

setup_frida_server() {
  echo "=== Setting up frida-server ==="
  command -v frida &> /dev/null || { echo "frida not found"; return 0; }

  FRIDA_VERSION=$(frida --version 2>/dev/null || echo "")
  [ -z "$FRIDA_VERSION" ] && { echo "No frida version"; return 0; }
  
  echo "Frida version: $FRIDA_VERSION"
  ABI=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r')
  [ -z "$ABI" ] && { echo "No ABI"; return 0; }

  URL="https://github.com/frida/frida/releases/download/${FRIDA_VERSION}/frida-server-${FRIDA_VERSION}-android-${ABI}.xz"
  echo "Downloading: $URL"

  mkdir -p /tmp/frida-server
  wget -q "$URL" -O /tmp/frida-server/frida-server.xz 2>/dev/null || { echo "Download failed"; return 0; }
  
  unxz -f /tmp/frida-server/frida-server.xz 2>/dev/null || true
  chmod +x /tmp/frida-server/frida-server 2>/dev/null || true

  adb push /tmp/frida-server/frida-server /data/local/tmp/frida-server 2>/dev/null || { echo "Push failed"; return 0; }
  adb shell "chmod 755 /data/local/tmp/frida-server" 2>/dev/null || true
  adb shell "pkill frida-server" 2>/dev/null || true
  sleep 1
  adb shell "nohup /data/local/tmp/frida-server >/dev/null 2>&1 &" 2>/dev/null || true
  sleep 3
  echo "frida-server setup complete"
}

launch_app() {
  echo "Launching $PKG ..."
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null || true
  sleep 5
}

try_root() {
  adb root 2>/dev/null || true
  sleep 2
  adb wait-for-device 2>/dev/null || true
}

method_d1_frida_dexdump_spawn() {
  echo ""
  echo "=== [D1] frida-dexdump (spawn) ==="
  mkdir -p "$OUTPUT_DIR/frida-dexdump-spawn"
  command -v frida-dexdump &> /dev/null || { echo "frida-dexdump not found"; return 0; }

  frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/frida-dexdump-spawn" \
    2>&1 | tee "$OUTPUT_DIR/frida-dexdump-spawn.log" || true
}

method_d2_frida_dexdump_attach() {
  echo ""
  echo "=== [D2] frida-dexdump (attach) ==="
  mkdir -p "$OUTPUT_DIR/frida-dexdump-attach"
  command -v frida-dexdump &> /dev/null || { echo "frida-dexdump not found"; return 0; }

  launch_app
  frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/frida-dexdump-attach" \
    2>&1 | tee "$OUTPUT_DIR/frida-dexdump-attach.log" || true
}

method_d3_frida_memory_scan() {
  echo ""
  echo "=== [D3] Frida Memory Scanner ==="
  mkdir -p "$OUTPUT_DIR/frida-memory-scan"
  command -v frida &> /dev/null || { echo "frida not found"; return 0; }

  cat > /tmp/memory_scan.js << 'FRIDA_SCRIPT'
  function scanAndDump() {
    var count = 0;
    console.log("[*] Scanning memory for DEX files...");
    Process.enumerateRanges('r--').forEach(function(range) {
      if (range.size < 100000 || range.size > 100000000) return;
      try {
        var magic = Memory.readUtf8String(range.base, 4);
        if (magic === "dex\n" || magic === "dey\n") {
          count++;
          var fileName = "/data/local/tmp/dumped_" + count + ".dex";
          console.log("[*] Found " + magic + " at " + range.base);
          var file = new File(fileName, "wb");
          file.write(Memory.readByteArray(range.base, range.size));
          file.close();
        }
      } catch (e) {}
    });
    console.log("[*] Total DEX found: " + count);
  }
  setTimeout(scanAndDump, 15000);
FRIDA_SCRIPT

  launch_app
  timeout 30 frida -U -f "$PKG" -l /tmp/memory_scan.js --no-pause \
    2>&1 | tee "$OUTPUT_DIR/frida-memory-scan.log" || true

  adb pull /data/local/tmp/ "$OUTPUT_DIR/frida-memory-scan/" 2>/dev/null || true
  adb shell "rm -f /data/local/tmp/dumped_*.dex" 2>/dev/null || true
}

method_d14_apktool_emulator() {
  echo ""
  echo "=== [D14] Apktool on Emulator ==="
  mkdir -p "$OUTPUT_DIR/apktool-emulator"

  APK_PATH=$(adb shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
  echo "APK path: $APK_PATH"

  [ -n "$APK_PATH" ] && adb pull "$APK_PATH" "$OUTPUT_DIR/apktool-emulator/base.apk" 2>/dev/null || true

  if [ -f "$OUTPUT_DIR/apktool-emulator/base.apk" ] && command -v apktool &> /dev/null; then
    apktool d -f "$OUTPUT_DIR/apktool-emulator/base.apk" \
      -o "$OUTPUT_DIR/apktool-emulator/decoded" 2>&1 | tee "$OUTPUT_DIR/apktool-emulator.log" || true
  fi
}

# ============================================================
# Main execution
# ============================================================
wait_for_boot || true
install_apk || true
setup_frida_server || true

method_d1_frida_dexdump_spawn || true
method_d2_frida_dexdump_attach || true
method_d3_frida_memory_scan || true
method_d14_apktool_emulator || true

# ============================================================
# Summary
# ============================================================
echo ""
echo "=========================================="
echo "  DYNAMIC UNPACKING COMPLETE"
echo "=========================================="

DEX_COUNT=$(find "$OUTPUT_DIR" -name "*.dex" -type f 2>/dev/null | wc -l || echo "0")
echo "Total DEX files found: $DEX_COUNT"

find "$OUTPUT_DIR" -type f 2>/dev/null | head -50 || true

cat > "$OUTPUT_DIR/SUMMARY.md" << EOF
# Jiagu Dynamic Unpacking Summary

- **Package**: \`$PKG\`
- **Date**: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
- **DEX files found**: $DEX_COUNT
EOF

echo "Summary written to $OUTPUT_DIR/SUMMARY.md"
exit 0
