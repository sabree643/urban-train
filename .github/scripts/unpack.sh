#!/bin/bash

echo "Starting unpack..."

# Setup
WORKSPACE="$GITHUB_WORKSPACE"
OUTPUT_DIR="$WORKSPACE/dump_output"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

# Get package name
PKG=$(aapt dump badging "$APK" 2>/dev/null | grep package | head -1 | cut -d"'" -f2)
echo "Package: $PKG"

# Wait for emulator
adb wait-for-device
sleep 30
adb shell input keyevent 82

# Install APK
adb install -r -g "$APK" || adb install -r "$APK" || echo "Install failed"

# Setup Frida
FRIDA_VER=$(frida --version)
ABI=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
echo "Frida: $FRIDA_VER ABI: $ABI"

wget -q "https://github.com/frida/frida/releases/download/$FRIDA_VER/frida-server-$FRIDA_VER-android-$ABI.xz" -O /tmp/fs.xz
unxz -f /tmp/fs.xz
chmod +x /tmp/fs
adb push /tmp/fs /data/local/tmp/fs
adb shell chmod 755 /data/local/tmp/fs
adb shell pkill fs
sleep 1
adb shell nohup /data/local/tmp/fs &
sleep 5

# Method 1: frida-dexdump spawn
echo "=== Method 1: spawn ==="
mkdir -p "$OUTPUT_DIR/dexdump-spawn"
frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/dexdump-spawn" || true
ls "$OUTPUT_DIR/dexdump-spawn/"

# Method 2: frida-dexdump attach
echo "=== Method 2: attach ==="
mkdir -p "$OUTPUT_DIR/dexdump-attach"
adb shell monkey -p "$PKG" 1
sleep 15
frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/dexdump-attach" || true
ls "$OUTPUT_DIR/dexdump-attach/"

# Collect DEX
echo "=== Collecting DEX ==="
mkdir -p "$OUTPUT_DIR/all-dex"
find "$OUTPUT_DIR" -name "*.dex" -exec cp {} "$OUTPUT_DIR/all-dex/" \;
DEX_COUNT=$(find "$OUTPUT_DIR/all-dex" -name "*.dex" | wc -l)
echo "Found $DEX_COUNT DEX files"

# Repack
if [ "$DEX_COUNT" -gt 0 ]; then
  echo "=== Repacking ==="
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
  
  keytool -genkeypair -keystore debug.keystore -storepass android -alias androiddebugkey -keypass android -keyalg RSA -keysize 2048 -validity 10000 -dname "CN=Android Debug,O=Android,C=US"
  
  zipalign -f 4 unsigned.apk aligned.apk
  apksigner sign --ks debug.keystore --ks-pass pass:android --key-pass pass:android --out "$WORKSPACE/decrypted-signed.apk" aligned.apk
  
  echo "Done! APK: $WORKSPACE/decrypted-signed.apk"
  ls -la "$WORKSPACE/decrypted-signed.apk"
else
  echo "No DEX found"
fi

echo "FINISHED"
