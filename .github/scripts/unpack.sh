#!/bin/bash

echo "=== ADVANCED JIAGU UNPACKER ==="

WORKSPACE="$GITHUB_WORKSPACE"
OUTPUT_DIR="$WORKSPACE/dump_output"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

# Get package name
PKG=$(aapt dump badging "$APK" 2>/dev/null | grep package | head -1 | cut -d"'" -f2)
echo "Package: $PKG"

# ============================================================
# STEP 1: Wait for emulator and hide it
# ============================================================
echo "=== Waiting for emulator ==="
adb wait-for-device
sleep 30

# Anti-emulator: Change device fingerprints
echo "=== Hiding emulator ==="
adb shell "settings put global window_animation_scale 0.0"
adb shell "settings put global transition_animation_scale 0.0"
adb shell "settings put global animator_duration_scale 0.0"

# Change model/manufacturer to look like real device
adb shell "setprop ro.product.model Pixel 3"
adb shell "setprop ro.product.manufacturer Google"
adb shell "setprop ro.product.brand google"
adb shell "setprop ro.product.name sargo"
adb shell "setprop ro.product.device sargo"
adb shell "setprop ro.build.product sargo"

# Hide emulator-specific props
adb shell "setprop ro.kernel.qemu 0"
adb shell "setprop ro.hardware goldfish"
adb shell "setprop ro.hardware.goldfish audio.primary.goldfish"
adb shell "setprop ro.bootloader unknown"
adb shell "setprop ro.build.type user"
adb shell "setprop ro.build.tags release-keys"
adb shell "setprop ro.build.fingerprint google/sargo/sargo:10/QQ3A.200805.001/6578210:user/release-keys"

# Unlock screen
adb shell input keyevent 82
sleep 2

# ============================================================
# STEP 2: Install APK
# ============================================================
echo "=== Installing APK ==="
adb install -r -g "$APK" || adb install -r "$APK" || echo "Install failed"

# ============================================================
# STEP 3: Setup Frida with anti-detection
# ============================================================
echo "=== Setting up Frida (hidden) ==="
FRIDA_VER=$(frida --version)
ABI=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
echo "Frida: $FRIDA_VER ABI: $ABI"

# Download frida-server
wget -q "https://github.com/frida/frida/releases/download/$FRIDA_VER/frida-server-$FRIDA_VER-android-$ABI.xz" -O /tmp/fs.xz
unxz -f /tmp/fs.xz

# Rename to hide from detection
cp /tmp/fs /tmp/mediaserver
chmod +x /tmp/mediaserver
adb push /tmp/mediaserver /data/local/tmp/mediaserver

# Start with different name
adb shell chmod 755 /data/local/tmp/mediaserver
adb shell "pkill -f frida" 2>/dev/null
sleep 1
adb shell "nohup /data/local/tmp/mediaserver -l 0.0.0.0:27042 >/dev/null 2>&1 &"
sleep 5

# Test connection
frida-ps -U 2>/dev/null | head -5 || echo "Frida not responding"

# ============================================================
# STEP 4: Method 1 - frida-dexdump with spawn
# ============================================================
echo ""
echo "=== Method 1: frida-dexdump spawn ==="
mkdir -p "$OUTPUT_DIR/m1-spawn"
frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/m1-spawn" 2>&1 || true
ls "$OUTPUT_DIR/m1-spawn/" 2>/dev/null

# ============================================================
# STEP 5: Method 2 - frida-dexdump attach
# ============================================================
echo ""
echo "=== Method 2: frida-dexdump attach ==="
mkdir -p "$OUTPUT_DIR/m2-attach"
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
sleep 15
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m2-attach" 2>&1 || true
ls "$OUTPUT_DIR/m2-attach/" 2>/dev/null

# ============================================================
# STEP 6: Method 3 - Launch app and wait for decryption
# ============================================================
echo ""
echo "=== Method 3: Wait and dump ==="
mkdir -p "$OUTPUT_DIR/m3-wait"
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
sleep 20

# Try frida-dexdump again after app fully loads
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m3-wait" 2>&1 || true
ls "$OUTPUT_DIR/m3-wait/" 2>/dev/null

# ============================================================
# STEP 7: Method 4 - Pull DEX from app data
# ============================================================
echo ""
echo "=== Method 4: Pull from app data ==="
mkdir -p "$OUTPUT_DIR/m4-datapull"

# Try to get root
adb root 2>/dev/null
sleep 2

# Look for DEX files in app data
adb shell "find /data/data/$PKG -name '*.dex' 2>/dev/null" | while read f; do
  echo "Found: $f"
  adb pull "$f" "$OUTPUT_DIR/m4-datapull/" 2>/dev/null
done

# Also check cache
adb shell "find /data/data/$PKG/cache -type f 2>/dev/null" | while read f; do
  adb pull "$f" "$OUTPUT_DIR/m4-datapull/" 2>/dev/null
done

ls "$OUTPUT_DIR/m4-datapull/" 2>/dev/null

# ============================================================
# STEP 8: Method 5 - Pull from /data/app
# ============================================================
echo ""
echo "=== Method 5: Pull from /data/app ==="
mkdir -p "$OUTPUT_DIR/m5-apppull"

APK_PATH=$(adb shell pm path "$PKG" 2>/dev/null | tr -d '\r' | sed 's/package://')
echo "APK path: $APK_PATH"

if [ -n "$APK_PATH" ]; then
  adb pull "$APK_PATH" "$OUTPUT_DIR/m5-apppull/base.apk" 2>/dev/null
  ls "$OUTPUT_DIR/m5-apppull/"
fi

# ============================================================
# STEP 9: Method 6 - Run app longer and dump
# ============================================================
echo ""
echo "=== Method 6: Extended wait ==="
mkdir -p "$OUTPUT_DIR/m6-extended"

# Launch and let it run
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1
sleep 30

# Try dump again
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/m6-extended" 2>&1 || true
ls "$OUTPUT_DIR/m6-extended/" 2>/dev/null

# ============================================================
# STEP 10: Collect all DEX files
# ============================================================
echo ""
echo "=== Collecting all DEX ==="
mkdir -p "$OUTPUT_DIR/all-dex"
find "$OUTPUT_DIR" -name "*.dex" -exec cp {} "$OUTPUT_DIR/all-dex/" \; 2>/dev/null
DEX_COUNT=$(find "$OUTPUT_DIR/all-dex" -name "*.dex" | wc -l)
echo "Total DEX files: $DEX_COUNT"
ls "$OUTPUT_DIR/all-dex/"

# ============================================================
# STEP 11: Also collect any interesting files
# ============================================================
echo ""
echo "=== Collecting all files ==="
find "$OUTPUT_DIR" -type f -name "*.dex" -o -name "*.jar" -o -name "*.apk" | head -50

# ============================================================
# STEP 12: Repack if DEX found
# ============================================================
if [ "$DEX_COUNT" -gt 0 ]; then
  echo ""
  echo "=== Repacking APK ==="
  mkdir -p "$OUTPUT_DIR/repack"
  cd "$OUTPUT_DIR/repack"
  
  unzip -o "$APK" -d extracted/
  
  i=1
  for dex in $(find "$OUTPUT_DIR/all-dex" -name "*.dex" | sort); do
    if [ $i -eq 1 ]; then
      cp "$dex" extracted/classes.dex
    else
      cp "$dex" extracted/classes$i.dex
    fi
    i=$((i + 1))
  done
  
  cd extracted
  zip -r ../unsigned.apk .
  cd ..
  
  keytool -genkeypair -keystore debug.keystore -storepass android -alias androiddebugkey -keypass android -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US" 2>/dev/null
  
  zipalign -f 4 unsigned.apk aligned.apk 2>/dev/null || cp unsigned.apk aligned.apk
  apksigner sign --ks debug.keystore --ks-pass pass:android --key-pass pass:android --out "$WORKSPACE/decrypted-signed.apk" aligned.apk 2>&1
  
  echo "Signed APK: $WORKSPACE/decrypted-signed.apk"
  ls -la "$WORKSPACE/decrypted-signed.apk"
else
  echo "No DEX files found"
fi

# ============================================================
# STEP 13: Generate report
# ============================================================
echo ""
echo "=== REPORT ==="
echo "Package: $PKG"
echo "DEX files found: $DEX_COUNT"
echo ""
echo "All output:"
find "$OUTPUT_DIR" -type f | head -50

echo ""
echo "=== DONE ==="
