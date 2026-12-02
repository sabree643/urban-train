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

OUTPUT_DIR="$WORKSPACE/dump_output/static"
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
echo "  STATIC ANALYSIS STARTED"
echo "=========================================="

# ============================================================
# Method S1: Packer Detection
# ============================================================
method_s1_packer_detection() {
  echo ""
  echo "=== [S1] Packer Detection ==="
  mkdir -p "$OUTPUT_DIR/packer-detection"

  python3 << 'PYEOF' 2>&1 | tee "$OUTPUT_DIR/packer-detection/report.txt" || true
from androguard.core.apk import APK
import os

apk_path = os.environ.get("TARGET_APK", "/github/workspace/target.apk")
if not os.path.exists(apk_path):
    # Try relative path
    apk_path = "target.apk"
    if not os.path.exists(apk_path):
        print(f"ERROR: APK not found")
        exit(1)

PACKER_SIGNATURES = {
    "360 Jiagu (Qihoo)": ["libjiagu.so", "libjiagu_art.so", "libjiagu_x86.so", "com/qihoo/util/StubApp"],
    "Tencent Legu": ["libshell.so", "libshella-", "libshellx-", "com/tencent/bugly/legu/"],
    "Baidu Jiagu": ["libbaiduprotect.so", "libbdsrv.so", "com/baidu/protect/"],
    "Ali Jiagu": ["libmobisec.so", "libsgmain.so", "com/alibaba/"],
    "Bangcle": ["libbangcle.so", "libsecexe.so", "com/bangcle/"],
    "Ijiami": ["libijiami.so", "libexec.so", "com/ijiami/"],
    "General Shell": ["libprotectClass.so", "libDexHelper.so", "libexec.so"],
}

try:
    a = APK(apk_path)
    print(f"Package: {a.get_package()}")
    print(f"App Name: {a.get_app_name()}")
    print(f"Version: {a.get_androidversion_name()}")

    all_files = a.get_files()
    print(f"\nTotal files: {len(all_files)}")

    detected = {}
    for packer, sigs in PACKER_SIGNATURES.items():
        for sig in sigs:
            for f in all_files:
                if sig.lower() in f.lower():
                    detected.setdefault(packer, []).append(f)
                    break

    print("\n" + "="*50)
    if detected:
        print("DETECTED PACKER(S):")
        for packer, files in detected.items():
            print(f"  >>> {packer} <<<")
    else:
        print("No known packer signature detected.")

    libs = [f for f in all_files if f.startswith("lib/") and f.endswith(".so")]
    print(f"\nNative Libraries ({len(libs)}):")
    for lib in libs[:20]:
        print(f"  {lib}")

    assets = [f for f in all_files if f.startswith("assets/")]
    print(f"\nAssets ({len(assets)}):")
    for asset in assets[:20]:
        print(f"  {asset}")

except Exception as e:
    print(f"Error: {e}")
    import traceback
    traceback.print_exc()
PYEOF
}

# ============================================================
# Method S2: Apktool Extraction
# ============================================================
method_s2_apktool() {
  echo ""
  echo "=== [S2] Apktool Extraction ==="
  mkdir -p "$OUTPUT_DIR/apktool"
  
  command -v apktool &> /dev/null || { echo "apktool not found"; return 0; }
  
  apktool d -f -s "$APK" -o "$OUTPUT_DIR/apktool" 2>&1 | tee "$OUTPUT_DIR/apktool.log" || {
    apktool d -f "$APK" -o "$OUTPUT_DIR/apktool" 2>&1 | tee "$OUTPUT_DIR/apktool.log" || true
  }
}

# ============================================================
# Method S3: Unzip + Asset Analysis
# ============================================================
method_s3_unzip_assets() {
  echo ""
  echo "=== [S3] Unzip + Asset Analysis ==="
  mkdir -p "$OUTPUT_DIR/unzip"
  
  command -v unzip &> /dev/null || { echo "unzip not found"; return 0; }
  
  unzip -o "$APK" -d "$OUTPUT_DIR/unzip" 2>&1 | tee "$OUTPUT_DIR/unzip.log" || true

  if [ -d "$OUTPUT_DIR/unzip/assets" ]; then
    echo "Assets found:"
    ls -la "$OUTPUT_DIR/unzip/assets/"
    
    mkdir -p "$OUTPUT_DIR/assets"
    cp -r "$OUTPUT_DIR/unzip/assets/"* "$OUTPUT_DIR/assets/" 2>/dev/null || true

    python3 << 'PYEOF' || true
import os, struct

assets_dir = os.path.join(os.environ.get("OUTPUT_DIR", "."), "assets")
out_dir = os.path.join(os.environ.get("OUTPUT_DIR", "."), "extracted-dex")
os.makedirs(out_dir, exist_ok=True)

if not os.path.isdir(assets_dir):
    print("No assets directory")
    exit()

for fname in os.listdir(assets_dir):
    fpath = os.path.join(assets_dir, fname)
    if not os.path.isfile(fpath):
        continue
    try:
        with open(fpath, "rb") as f:
            data = f.read()
        print(f"\nFile: {fname} ({len(data)} bytes)")

        offset = 0
        while True:
            idx = data.find(b"dex\n", offset)
            if idx == -1:
                break
            version = data[idx+4:idx+7].decode("ascii", errors="ignore")
            if version in ("035", "036", "037", "038", "039", "040"):
                if idx + 112 <= len(data):
                    file_size = struct.unpack("<I", data[idx+32:idx+36])[0]
                    if 112 < file_size < len(data) - idx:
                        outpath = os.path.join(out_dir, f"{fname}_dex_{idx}.dex")
                        with open(outpath, "wb") as out:
                            out.write(data[idx:idx+file_size])
                        print(f"  [+] DEX found: {outpath}")
            offset = idx + 1
    except Exception as e:
        print(f"  Error: {e}")
PYEOF
  fi
}

# ============================================================
# Method S4: Androguard Deep Analysis
# ============================================================
method_s4_androguard() {
  echo ""
  echo "=== [S4] Androguard Deep Analysis ==="
  mkdir -p "$OUTPUT_DIR/androguard"

  python3 << 'PYEOF' 2>&1 | tee "$OUTPUT_DIR/androguard/analysis.txt" || true
try:
    from androguard.core.apk import APK
    from androguard.misc import AnalyzeAPK
    import os
    
    apk_path = os.environ.get("TARGET_APK", "target.apk")
    a, d, dx = AnalyzeAPK(apk_path)
    
    print(f"Package: {a.get_package()}")
    print(f"App Name: {a.get_app_name()}")

    classes = list(dx.get_classes())
    print(f"\nTotal classes: {len(classes)}")

    suspicious = []
    for cls in classes:
        name = str(cls.name)
        if any(x in name.lower() for x in ["qihoo", "tencent", "baidu", "stub", "shell", "packer", "jiagu"]):
            suspicious.append(name)

    if suspicious:
        print(f"\nSuspicious classes ({len(suspicious)}):")
        for s in suspicious[:30]:
            print(f"  {s}")

except Exception as e:
    print(f"Error: {e}")
PYEOF
}

# ============================================================
# Run all methods
# ============================================================
export TARGET_APK="$APK"
export OUTPUT_DIR="$OUTPUT_DIR"

method_s1_packer_detection || echo "S1 failed, continuing..."
method_s2_apktool || echo "S2 failed, continuing..."
method_s3_unzip_assets || echo "S3 failed, continuing..."
method_s4_androguard || echo "S4 failed, continuing..."

echo ""
echo "=========================================="
echo "  STATIC ANALYSIS COMPLETE"
echo "=========================================="
find "$OUTPUT_DIR" -type f 2>/dev/null | head -50 || true

exit 0
