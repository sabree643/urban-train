#!/bin/bash
set -u

PKG="$1"
WORKSPACE="$GITHUB_WORKSPACE"
OUTPUT_DIR="$WORKSPACE/dump_output"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

echo "=== ULTIMATE JIAGU UNPACKER ==="
echo "Package: $PKG"

# ============================================================
# PHASE 1: Deep emulator hiding
# ============================================================
echo "=== Phase 1: Hiding emulator ==="
adb wait-for-device
sleep 40

# Disable animations
adb shell settings put global window_animation_scale 0.0
adb shell settings put global transition_animation_scale 0.0
adb shell settings put global animator_duration_scale 0.0

# Change all device identifiers
adb shell setprop ro.product.model "SM-G950F"
adb shell setprop ro.product.manufacturer "samsung"
adb shell setprop ro.product.brand "samsung"
adb shell setprop ro.product.name "dream2lte"
adb shell setprop ro.product.device "dream2lte"
adb shell setprop ro.build.product "dream2lte"
adb shell setprop ro.build.version.release "9"
adb shell setprop ro.build.version.sdk "28"
adb shell setprop ro.hardware "samsungexynos8895"
adb shell setprop ro.board.platform "exynos5"
adb shell setprop ro.bootloader "G950FXXU3CRL7"
adb shell setprop ro.build.fingerprint "samsung/dream2lte/dream2lte:9/PKQ1.180710.001/G950FXXU3CRL7:user/release-keys"
adb shell setprop ro.build.display.id "PPR1.180610.011"
adb shell setprop ro.build.type "user"
adb shell setprop ro.build.tags "release-keys"
adb shell setprop ro.build.flavor "dream2lte-user"
adb shell setprop ro.build.description "dream2lte-user 9 PPR1.180610.011 release-keys"
adb shell setprop ro.build.characteristics "default"

# Hide emulator traces
adb shell setprop ro.kernel.qemu 0
adb shell setprop ro.kernel.android.qemud 0
adb shell setprop ro.kernel.android.checkjni 0
adb shell setprop ro.bootmode "unknown"
adb shell setprop ro.bootmode2 "unknown"
adb shell setprop ro.hardware.audio.primary "primary"
adb shell setprop ro.hardware.gps "gps"
adb shell setprop debug.qemu "0"
adb shell setprop qemu.hw.mainkeys "1"

# Hide root
adb shell setprop ro.debuggable 0
adb shell setprop service.adb.root 0

# Unlock screen
adb shell input keyevent 82
adb shell input keyevent 26
sleep 2

echo "Emulator hidden"

# ============================================================
# PHASE 2: Install APK
# ============================================================
echo "=== Phase 2: Installing APK ==="
adb install -r -g "$APK" 2>&1 || adb install -r "$APK" 2>&1 || echo "Install failed"

# ============================================================
# PHASE 3: Setup Frida (stealth mode)
# ============================================================
echo "=== Phase 3: Setting up Frida ==="
FRIDA_VER=$(frida --version)
ABI=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
echo "Frida: $FRIDA_VER ABI: $ABI"

# Download frida-server
wget -q "https://github.com/frida/frida/releases/download/$FRIDA_VER/frida-server-$FRIDA_VER-android-$ABI.xz" -O /tmp/fs.xz
unxz -f /tmp/fs.xz

# Rename to system process name
cp /tmp/fs /tmp/audioserver
chmod +x /tmp/audioserver
adb push /tmp/audioserver /data/local/tmp/audioserver
adb shell chmod 755 /data/local/tmp/audioserver

# Kill any existing
adb shell pkill -f frida 2>/dev/null
adb shell pkill -f fs 2>/dev/null
sleep 2

# Start frida-server
adb shell "nohup /data/local/tmp/audioserver -l 0.0.0.0:27042 >/dev/null 2>&1 &"
sleep 5

# Verify
frida-ps -U 2>/dev/null | head -10 || echo "Frida not responding"

# ============================================================
# PHASE 4: Method 1 - frida-dexdump spawn (fresh)
# ============================================================
echo ""
echo "=== Method 1: frida-dexdump spawn ==="
mkdir -p "$OUTPUT_DIR/m1"
frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/m1" 2>&1 || true
ls "$OUTPUT_DIR/m1/" 2>/dev/null

# ============================================================
# PHASE 5: Method 2 - Launch app, wait, then attach
# ============================================================
echo ""
echo "=== Method 2: Launch and attach ==="
mkdir -p "$OUTPUT_DIR/m2"
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null
sleep 20
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m2" 2>&1 || true
ls "$OUTPUT_DIR/m2/" 2>/dev/null

# ============================================================
# PHASE 6: Method 3 - Multiple launches with dumps
# ============================================================
echo ""
echo "=== Method 3: Multiple attempts ==="
mkdir -p "$OUTPUT_DIR/m3"
for i in 1 2 3; do
  echo "Attempt $i..."
  adb shell am force-stop "$PKG" 2>/dev/null
  sleep 2
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null
  sleep 15
  frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m3" 2>&1 || true
done
ls "$OUTPUT_DIR/m3/" 2>/dev/null

# ============================================================
# PHASE 7: Method 4 - Memory dump via Frida script
# ============================================================
echo ""
echo "=== Method 4: Memory dump ==="
mkdir -p "$OUTPUT_DIR/m4"

cat > /tmp/dump.js <<'JSEOF'
setTimeout(function() {
  var count = 0;
  Process.enumerateRanges('r--').forEach(function(r) {
    if (r.size < 50000 || r.size > 100000000) return;
    try {
      if (Memory.readUtf8String(r.base, 4) === 'dex\n') {
        count++;
        var f = new File('/data/local/tmp/dump_' + count + '.dex', 'wb');
        f.write(Memory.readByteArray(r.base, r.size));
        f.close();
        console.log('DEX at ' + r.base + ' size ' + r.size);
      }
    } catch(e) {}
  });
  console.log('Total: ' + count);
}, 20000);
JSEOF

adb shell am force-stop "$PKG" 2>/dev/null
sleep 2
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null
timeout 35 frida -U -f "$PKG" -l /tmp/dump.js --no-pause 2>&1 || true
adb pull /data/local/tmp/ "$OUTPUT_DIR/m4/" 2>/dev/null || true
adb shell rm -f /data/local/tmp/dump_*.dex 2>/dev/null
ls "$OUTPUT_DIR/m4/" 2>/dev/null

# ============================================================
# PHASE 8: Method 5 - Pull from app directories
# ============================================================
echo ""
echo "=== Method 5: Pull app files ==="
mkdir -p "$OUTPUT_DIR/m5"

# Try root
adb root 2>/dev/null
sleep 2

# Search for DEX in app data
adb shell "find /data/data/$PKG -type f -name '*.dex' 2>/dev/null" | while read f; do
  echo "Found: $f"
  adb pull "$f" "$OUTPUT_DIR/m5/" 2>/dev/null
done

# Search in cache
adb shell "find /data/data/$PKG/cache -type f 2>/dev/null" | while read f; do
  adb pull "$f" "$OUTPUT_DIR/m5/" 2>/dev/null
done

# Search in files
adb shell "find /data/data/$PKG/files -type f 2>/dev/null" | while read f; do
  adb pull "$f" "$OUTPUT_DIR/m5/" 2>/dev/null
done

ls "$OUTPUT_DIR/m5/" 2>/dev/null

# ============================================================
# PHASE 9: Method 6 - Pull libjiagu and related files
# ============================================================
echo ""
echo "=== Method 6: Pull native libs ==="
mkdir -p "$OUTPUT_DIR/m6"

# Pull libjiagu
adb shell "find /data/app -name 'libjiagu*' 2>/dev/null" | while read f; do
  echo "Found: $f"
  adb pull "$f" "$OUTPUT_DIR/m6/" 2>/dev/null
done

# Pull libshell
adb shell "find /data/app -name 'libshell*' 2>/dev/null" | while read f; do
  adb pull "$f" "$OUTPUT_DIR/m6/" 2>/dev/null
done

ls "$OUTPUT_DIR/m6/" 2>/dev/null

# ============================================================
# PHASE 10: Method 7 - Long wait and dump
# ============================================================
echo ""
echo "=== Method 7: Extended wait ==="
mkdir -p "$OUTPUT_DIR/m7"

# Launch and let it run for 60 seconds
adb shell am force-stop "$PKG" 2>/dev/null
sleep 2
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null
sleep 60

# Try dump
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m7" 2>&1 || true
ls "$OUTPUT_DIR/m7/" 2>/dev/null

# ============================================================
# PHASE 11: Collect and analyze
# ============================================================
echo ""
echo "=== Collecting results ==="
mkdir -p "$OUTPUT_DIR/all-dex"
find "$OUTPUT_DIR" -name "*.dex" -exec cp {} "$OUTPUT_DIR/all-dex/" \; 2>/dev/null
DEX_COUNT=$(find "$OUTPUT_DIR/all-dex" -name "*.dex" | wc -l)
echo "Total DEX files: $DEX_COUNT"

# Show sizes
ls -la "$OUTPUT_DIR/all-dex/"

# Check DEX validity
for dex in "$OUTPUT_DIR/all-dex"/*.dex; do
  if [ -f "$dex" ]; then
    SIZE=$(stat -c%s "$dex" 2>/dev/null || stat -f%z "$dex" 2>/dev/null)
    HEADER=$(xxd -l 8 "$dex" 2>/dev/null | head -1)
    echo "File: $(basename "$dex") Size: $SIZE Header: $HEADER"
  fi
done

echo ""
echo "=== DONE ==="
echo "Check dump_output/ for results"
