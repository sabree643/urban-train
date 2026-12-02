#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
OUTPUT_DIR="$WORKSPACE/dump_output/static"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

echo "=========================================="
echo "  STATIC ANALYSIS STARTED"
echo "=========================================="

# ============================================================
# Method S1: Packer Detection (identify which Jiagu is used)
# ============================================================
method_s1_packer_detection() {
  echo ""
  echo "=== [S1] Packer Detection ==="
  mkdir -p "$OUTPUT_DIR/packer-detection"

  python3 << 'PYEOF' | tee "$OUTPUT_DIR/packer-detection/report.txt"
from androguard.core.apk import APK
import os

apk_path = "/github/workspace/target.apk"

PACKER_SIGNATURES = {
    "360 Jiagu (Qihoo)": [
        "libjiagu.so", "libjiagu_art.so", "libjiagu_x86.so",
        "libjiagu_mips.so", "libjiagu_arm.so", "libjiagu_arm64.so",
        "com/qihoo/util/StubApp", "com/qihoo/packer/",
    ],
    "Tencent Legu (乐固)": [
        "libshell.so", "libshella-", "libshellx-",
        "com/tencent/bugly/legu/", "com/tencent/legu/",
    ],
    "Tencent Protector": ["libtprotector.so", "libtosprotection.so"],
    "Baidu Jiagu": ["libbaiduprotect.so", "libbdsrv.so", "com/baidu/protect/"],
    "Ali Jiagu (阿里)": [
        "libmobisec.so", "libmobisecz.so", "libpreverify1.so",
        "libsgmain.so", "libsgsecuritybody.so", "com/alibaba/",
    ],
    "Bangcle (梆梆)": ["libbangcle.so", "libsecexe.so", "libsecmain.so", "com/bangcle/"],
    "Ijiami (爱加密)": ["libijiami.so", "libexec.so", "libexecmain.so", "com/ijiami/"],
    "Naga (娜迦)": ["libnaga.so", "libnaga_jni.so"],
    "Secneo (通付盾)": ["libnesec.so", "libnesec_jni.so"],
    "Tongdun (同盾)": ["libtongdun.so", "libtdatamask.so"],
    "Yidun (易盾)": ["libyidun.so", "libydso.so"],
    "Netease Jiagu": ["libnuno.so", "libnunoz.so"],
    "Huawei Jiagu": ["libhwprotect.so"],
    "Wangjiang (网姬)": ["libwangjiang.so", "libwjprotect.so"],
    "通用 Shell 特征": [
        "libprotectClass.so", "libDexHelper.so", "libexec.so",
        "libstarsgeo.so", "libDaQian.so", "libapex.so", "libtup.so",
    ],
}

try:
    a = APK(apk_path)
    print(f"Package: {a.get_package()}")
    print(f"App Name: {a.get_app_name()}")
    print(f"Version: {a.get_androidversion_name()}")
    print(f"Min SDK: {a.get_min_sdk_version()}")
    print(f"Target SDK: {a.get_target_sdk_version()}")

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
            for f in files[:5]:
                print(f"      {f}")
    else:
        print("No known packer signature detected.")

    libs = [f for f in all_files if f.startswith("lib/") and f.endswith(".so")]
    print(f"\nNative Libraries ({len(libs)}):")
    for lib in libs:
        print(f"  {lib}")

    assets = [f for f in all_files if f.startswith("assets/")]
    print(f"\nAssets ({len(assets)}):")
    for asset in assets:
        print(f"  {asset}")

    dex_files = [f for f in all_files if f.endswith(".dex")]
    print(f"\nDEX Files ({len(dex_files)}):")
    for d in dex_files:
        print(f"  {d}")

    # Check application class
    manifest = a.get_android_manifest_xml()
    if manifest is not None:
        app = manifest.find(".//application")
        if app is not None:
            name = app.get("{http://schemas.android.com/apk/res/android}name", "")
            if name:
                print(f"\nApplication class: {name}")
                if any(x in name.lower() for x in ["stub", "shell", "proxy", "application"]):
                    print("  -> Likely shell/stub application class")

except Exception as e:
    print(f"Error: {e}")
    import traceback
    traceback.print_exc()
PYEOF
}

# ============================================================
# Method S2: Apktool Extraction (decompile shell APK structure)
# ============================================================
method_s2_apktool() {
  echo ""
  echo "=== [S2] Apktool Extraction ==="
  mkdir -p "$OUTPUT_DIR/apktool"
  apktool d -f -s "$APK" -o "$OUTPUT_DIR/apktool" 2>&1 | tee "$OUTPUT_DIR/apktool.log" || {
    echo "Apktool decode failed, trying without -s..."
    apktool d -f "$APK" -o "$OUTPUT_DIR/apktool" 2>&1 | tee "$OUTPUT_DIR/apktool.log" || true
  }
}

# ============================================================
# Method S3: Unzip + Asset Analysis (find encrypted dex)
# ============================================================
method_s3_unzip_assets() {
  echo ""
  echo "=== [S3] Unzip + Asset Analysis ==="
  mkdir -p "$OUTPUT_DIR/unzip"
  unzip -o "$APK" -d "$OUTPUT_DIR/unzip" 2>&1 | tee "$OUTPUT_DIR/unzip.log" || true

  echo ""
  echo "--- Assets directory ---"
  if [ -d "$OUTPUT_DIR/unzip/assets" ]; then
    ls -la "$OUTPUT_DIR/unzip/assets/"
    mkdir -p "$OUTPUT_DIR/assets"
    cp -r "$OUTPUT_DIR/unzip/assets/"* "$OUTPUT_DIR/assets/" 2>/dev/null || true

    echo ""
    echo "--- Scanning assets for DEX magic ---"
    python3 << 'PYEOF'
import os, struct

assets_dir = "/github/workspace/dump_output/assets"
out_dir = "/github/workspace/dump_output/static/extracted-dex"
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
        print(f"  Header: {data[:16].hex()}")

        # Search for DEX magic
        offset = 0
        found = 0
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
                        print(f"  [+] DEX found at offset {idx}, size {file_size} -> {outpath}")
                        found += 1
            offset = idx + 1
        if found == 0:
            print("  No DEX magic found")
    except Exception as e:
        print(f"  Error reading {fname}: {e}")
PYEOF
  else
    echo "No assets directory found"
  fi

  echo ""
  echo "--- Lib directory ---"
  if [ -d "$OUTPUT_DIR/unzip/lib" ]; then
    find "$OUTPUT_DIR/unzip/lib" -type f | head -30
  fi
}

# ============================================================
# Method S4: Androguard Deep Analysis
# ============================================================
method_s4_androguard() {
  echo ""
  echo "=== [S4] Androguard Deep Analysis ==="
  mkdir -p "$OUTPUT_DIR/androguard"

  python3 << 'PYEOF' 2>&1 | tee "$OUTPUT_DIR/androguard/analysis.txt"
from androguard.core.apk import APK
from androguard.misc import AnalyzeAPK
import os

apk_path = "/github/workspace/target.apk"

try:
    a, d, dx = AnalyzeAPK(apk_path)
    print(f"Package: {a.get_package()}")
    print(f"App Name: {a.get_app_name()}")

    # List all classes
    classes = list(dx.get_classes())
    print(f"\nTotal classes: {len(classes)}")

    # Find suspicious classes
    suspicious = []
    for cls in classes:
        name = str(cls.name)
        if any(x in name.lower() for x in [
            "qihoo", "tencent", "baidu", "alibaba", "bangcle",
            "ijiami", "naga", "secneo", "tongdun", "yidun",
            "stub", "shell", "packer", "protect", "jiagu",
            "legu", "mobisec", "baiduprotect"
        ]):
            suspicious.append(name)

    if suspicious:
        print(f"\nSuspicious classes ({len(suspicious)}):")
        for s in suspicious[:50]:
            print(f"  {s}")

    # List methods that reference dex loading
    print("\n--- Dex loading related methods ---")
    for method in dx.get_methods():
        m_str = str(method)
        if any(x in m_str.lower() for x in ["loaddex", "dexfile", "classloader", "loadclass"]):
            print(f"  {method}")

except Exception as e:
    print(f"Error: {e}")
    import traceback
    traceback.print_exc()
PYEOF
}

# ============================================================
# Method S5: Android-Unpacker (strazzere) - static shell detection
# ============================================================
method_s5_android_unpacker() {
  echo ""
  echo "=== [S5] Android-Unpacker (strazzere) ==="
  mkdir -p "$OUTPUT_DIR/android-unpacker"

  if [ ! -d /tmp/android-unpacker ]; then
    git clone --depth 1 https://github.com/strazzere/android-unpacker.git /tmp/android-unpacker 2>/dev/null || {
      echo "Failed to clone android-unpacker"
      return 1
    }
  fi

  # Run decompile script if available
  if [ -f /tmp/android-unpacker/decompile_apk.sh ]; then
    bash /tmp/android-unpacker/decompile_apk.sh "$APK" 2>&1 | tee "$OUTPUT_DIR/android-unpacker.log" || true
  else
    echo "android-unpacker scripts not found, skipping"
  fi
}

# ============================================================
# Method S6: dexExtractor (strazzere) - extract from encrypted assets
# ============================================================
method_s6_dexextractor() {
  echo ""
  echo "=== [S6] dexExtractor ==="
  mkdir -p "$OUTPUT_DIR/dexextractor"

  if [ ! -d /tmp/dexExtractor ]; then
    git clone --depth 1 https://github.com/strazzere/dexExtractor.git /tmp/dexExtractor 2>/dev/null || {
      echo "Failed to clone dexExtractor"
      return 1
    }
  fi

  # dexExtractor needs to be compiled for Android; try prebuilt or compile
  if [ -f /tmp/dexExtractor/dex_extractor.py ]; then
    python3 /tmp/dexExtractor/dex_extractor.py "$APK" "$OUTPUT_DIR/dexextractor" 2>&1 | tee "$OUTPUT_DIR/dexextractor.log" || true
  else
    # Fallback: Python-based extraction from assets
    python3 << 'PYEOF'
import os, struct, zipfile

apk = "/github/workspace/target.apk"
out_dir = "/github/workspace/dump_output/static/dexextractor"
os.makedirs(out_dir, exist_ok=True)

with zipfile.ZipFile(apk, 'r') as z:
    for name in z.namelist():
        if not name.startswith("assets/"):
            continue
        data = z.read(name)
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
                        outpath = os.path.join(out_dir, f"{os.path.basename(name)}_{idx}.dex")
                        with open(outpath, "wb") as f:
                            f.write(data[idx:idx+file_size])
                        print(f"Extracted: {outpath} ({file_size} bytes)")
            offset = idx + 1
print("dexExtractor fallback complete")
PYEOF
  fi
}

# ============================================================
# Run all static methods
# ============================================================
method_s1_packer_detection
method_s2_apktool
method_s3_unzip_assets
method_s4_androguard
method_s5_android_unpacker || true
method_s6_dexextractor || true

echo ""
echo "=========================================="
echo "  STATIC ANALYSIS COMPLETE"
echo "=========================================="
echo "Output files:"
find "$OUTPUT_DIR" -type f | head -50
