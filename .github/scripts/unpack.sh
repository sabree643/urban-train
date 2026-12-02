#!/usr/bin/env bash
set -uo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
OUTPUT_DIR="$WORKSPACE/dump_output"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

echo "=========================================="
echo "  JIAGU UNPACKER - STARTED"
echo "=========================================="
echo "Workspace: $WORKSPACE"
echo "APK: $APK"
ls -la

# ============================================================
# Get package name
# ============================================================
PKG=$(aapt dump badging "$APK" 2>/dev/null | grep "package:" | sed -n "s/package: name='$[^']*$'.*/\1/p")
echo "Package: $PKG"

# ============================================================
# Wait for emulator
# ============================================================
echo "Waiting for emulator..."
adb wait-for-device
timeout 120 adb shell 'while [[ -z $(getprop sys.boot_completed) ]]; do sleep 1; done'
adb shell input keyevent 82
sleep 2
echo "Emulator ready"

# ============================================================
# Install APK
# ============================================================
echo "Installing APK..."
adb install -r -g "$APK" 2>&1 || adb install -r "$APK" 2>&1 || echo "Install failed"

# ============================================================
# Setup Frida Server
# ============================================================
echo "Setting up Frida..."
FRIDA_VERSION=$(frida --version)
ABI=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
echo "Frida: $FRIDA_VERSION, ABI: $ABI"

wget -q "https://github.com/frida/frida/releases/download/${FRIDA_VERSION}/frida-server-${FRIDA_VERSION}-android-${ABI}.xz" -O /tmp/fs.xz
unxz -f /tmp/fs.xz
chmod +x /tmp/fs
adb push /tmp/fs /data/local/tmp/fs
adb shell "chmod 755 /data/local/tmp/fs"
adb shell "pkill fs" 2>/dev/null || true
sleep 1
adb shell "nohup /data/local/tmp/fs >/dev/null 2>&1 &"
sleep 3
frida-ps -U | head -5

# ============================================================
# Method 1: frida-dexdump (spawn)
# ============================================================
echo ""
echo "=== Method 1: frida-dexdump spawn ==="
mkdir -p "$OUTPUT_DIR/dexdump-spawn"
frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/dexdump-spawn" 2>&1 || true
ls -la "$OUTPUT_DIR/dexdump-spawn/"

# ============================================================
# Method 2: frida-dexdump (attach)
# ============================================================
echo ""
echo "=== Method 2: frida-dexdump attach ==="
mkdir -p "$OUTPUT_DIR/dexdump-attach"
adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null || true
sleep 10
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/dexdump-attach" 2>&1 || true
ls -la "$OUTPUT_DIR/dexdump-attach/"

# ============================================================
# Method 3: Memory scan
# ============================================================
echo ""
echo "=== Method 3: Memory scan ==="
mkdir -p "$OUTPUT_DIR/memory-scan"

cat > /tmp/scan.js << 'EOF'
setTimeout(function() {
  var count = 0;
  Process.enumerateRanges('r--').forEach(function(r) {
    if (r.size < 100000 || r.size > 50000000) return;
    try {
      if (Memory.readUtf8String(r.base, 4) === "dex\n") {
        count++;
        var f = new File("/data/local/tmp/d_" + count + ".dex", "wb");
        f.write(Memory.readByteArray(r.base, r.size));
        f.close();
        console.log("Found DEX at " + r.base);
      }
    } catch(e) {}
  });
  console.log("Total: " + count);
}, 15000);
EOF

adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null || true
timeout 30 frida -U -f "$PKG" -l /tmp/scan.js --no-pause 2>&1 || true
adb pull /data/local/tmp/ "$OUTPUT_DIR/memory-scan/" 2>/dev/null || true
adb shell "rm -f /data/local/tmp/d_*.dex" 2>/dev/null || true

# ============================================================
# Collect all DEX files
# ============================================================
echo ""
echo "=== Collecting DEX files ==="
mkdir -p "$OUTPUT_DIR/all-dex"
find "$OUTPUT_DIR" -name "*.dex" -type f -exec cp {} "$OUTPUT_DIR/all-dex/" \; 2>/dev/null || true
DEX_COUNT=$(find "$OUTPUT_DIR/all-dex" -name "*.dex" | wc -l)
echo "Total DEX files: $DEX_COUNT"
ls -la "$OUTPUT_DIR/all-dex/"

# ============================================================
# Repack APK
# ============================================================
if [ "$DEX_COUNT" -gt 0 ]; then
  echo ""
  echo "=== Repacking APK ==="
  mkdir -p "$OUTPUT_DIR/repack"
  cd "$OUTPUT_DIR/repack"
  
  # Extract original APK
  unzip -o "$APK" -d extracted/ > /dev/null 2>&1
  
  # Replace classes.dex with dumped DEX
  i=1
  for dex in $(find "$OUTPUT_DIR/all-dex" -name "*.dex" | sort); do
    if [ $i -eq 1 ]; then
      cp "$dex" extracted/classes.dex
    else
      cp "$dex" extracted/classes${i}.dex
    fi
    i=$((i + 1))
  done
  
  # Repack
  cd extracted
  zip -r ../repacked-unsigned.apk . > /dev/null 2>&1
  cd ..
  
  # Generate keystore
  keytool -genkeypair -v \
    -keystore debug.keystore \
    -storepass android -alias androiddebugkey \
    -keypass android -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=Android Debug,O=Android,C=US" 2>/dev/null
  
  # Zipalign
  zipalign -f 4 repacked-unsigned.apk repacked-aligned.apk 2>/dev/null || cp repacked-unsigned.apk repacked-aligned.apk
  
  # Sign
  apksigner sign \
    --ks debug.keystore \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$WORKSPACE/decrypted-signed.apk" \
    repacked-aligned.apk 2>&1
  
  echo "Signed APK created!"
  ls -la "$WORKSPACE/decrypted-signed.apk"
else
  echo "No DEX files found - cannot repack"
fi

echo ""
echo "=========================================="
echo "  DONE"
echo "=========================================="
ls -la "$OUTPUT_DIR/"