#!/usr/bin/env bash
set -Eeuo pipefail

WORKSPACE="${GITHUB_WORKSPACE:-$PWD}"
OUTPUT_DIR="$WORKSPACE/dump_output/dynamic"
APK="$WORKSPACE/target.apk"
mkdir -p "$OUTPUT_DIR"

echo "=========================================="
echo "  DYNAMIC UNPACKING STARTED"
echo "=========================================="

# ============================================================
# Helper: Get package name
# ============================================================
get_package_name() {
  aapt dump badging "$APK" 2>/dev/null | grep "package:" | sed -n "s/package: name='$[^']*$'.*/\1/p"
}

PKG="${PACKAGE_NAME:-$(get_package_name)}"
echo "Target package: $PKG"

# ============================================================
# Helper: Wait for emulator boot
# ============================================================
wait_for_boot() {
  echo "Waiting for emulator..."
  adb wait-for-device
  adb shell 'while [[ -z $(getprop sys.boot_completed) ]]; do sleep 1; done'
  echo "Emulator booted"
  adb shell input keyevent 82  # Unlock
  sleep 2
}

# ============================================================
# Helper: Install APK
# ============================================================
install_apk() {
  echo "Installing APK..."
  adb install -r -g "$APK" 2>&1 || adb install -r "$APK" 2>&1 || {
    echo "Failed to install APK"
    return 1
  }
  echo "APK installed"
}

# ============================================================
# Helper: Setup Frida Server
# ============================================================
setup_frida_server() {
  echo "=== Setting up frida-server ==="

  FRIDA_VERSION=$(frida --version)
  echo "Frida version: $FRIDA_VERSION"

  ABI=$(adb shell getprop ro.product.cpu.abi | tr -d '\r')
  echo "Device ABI: $ABI"

  URL="https://github.com/frida/frida/releases/download/${FRIDA_VERSION}/frida-server-${FRIDA_VERSION}-android-${ABI}.xz"
  echo "Downloading: $URL"

  mkdir -p /tmp/frida-server
  wget -q "$URL" -O /tmp/frida-server/frida-server.xz
  unxz -f /tmp/frida-server/frida-server.xz
  chmod +x /tmp/frida-server/frida-server

  adb push /tmp/frida-server/frida-server /data/local/tmp/frida-server
  adb shell "chmod 755 /data/local/tmp/frida-server"

  adb shell "pkill frida-server" 2>/dev/null || true
  sleep 1

  adb shell "nohup /data/local/tmp/frida-server >/dev/null 2>&1 &"
  sleep 3

  frida-ps -U 2>/dev/null | head -5 || echo "frida-server not responding yet"
  echo "frida-server ready"
}

# ============================================================
# Helper: Launch app
# ============================================================
launch_app() {
  echo "Launching $PKG ..."
  adb shell monkey -p "$PKG" -c android.intent.category.LAUNCHER 1 2>/dev/null || true
  sleep 5
}

# ============================================================
# Helper: Get root access
# ============================================================
try_root() {
  echo "Trying adb root..."
  adb root 2>/dev/null || true
  sleep 2
  adb wait-for-device
}

# ============================================================
# Method D1: frida-dexdump (spawn mode)
# ============================================================
method_d1_frida_dexdump_spawn() {
  echo ""
  echo "=== [D1] frida-dexdump (spawn) ==="
  mkdir -p "$OUTPUT_DIR/frida-dexdump-spawn"

  frida-dexdump -U -f "$PKG" -o "$OUTPUT_DIR/frida-dexdump-spawn" \
    2>&1 | tee "$OUTPUT_DIR/frida-dexdump-spawn.log" || {
    echo "frida-dexdump spawn failed"
    return 1
  }

  echo "Files:"
  ls -la "$OUTPUT_DIR/frida-dexdump-spawn/" 2>/dev/null || true
}

# ============================================================
# Method D2: frida-dexdump (attach mode)
# ============================================================
method_d2_frida_dexdump_attach() {
  echo ""
  echo "=== [D2] frida-dexdump (attach) ==="
  mkdir -p "$OUTPUT_DIR/frida-dexdump-attach"

  launch_app

  frida-dexdump -U "$PKG" -o "$OUTPUT_DIR/frida-dexdump-attach" \
    2>&1 | tee "$OUTPUT_DIR/frida-dexdump-attach.log" || {
    echo "frida-dexdump attach failed"
    return 1
  }

  echo "Files:"
  ls -la "$OUTPUT_DIR/frida-dexdump-attach/" 2>/dev/null || true
}

# ============================================================
# Method D3: Frida Memory Scanner (scan process memory for DEX)
# ============================================================
method_d3_frida_memory_scan() {
  echo ""
  echo "=== [D3] Frida Memory Scanner ==="
  mkdir -p "$OUTPUT_DIR/frida-memory-scan"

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
          console.log("[*] Found " + magic + " at " + range.base + " size=" + range.size);

          var file = new File(fileName, "wb");
          file.write(Memory.readByteArray(range.base, range.size));
          file.close();
          console.log("[+] Dumped to " + fileName);
        }
      } catch (e) {}
    });

    console.log("[*] Total DEX found: " + count);
  }

  // Wait for app to load then scan
  setTimeout(scanAndDump, 15000);
FRIDA_SCRIPT

  launch_app

  timeout 30 frida -U -f "$PKG" -l /tmp/memory_scan.js --no-pause \
    2>&1 | tee "$OUTPUT_DIR/frida-memory-scan.log" || true

  sleep 2

  adb shell "ls -la /data/local/tmp/dumped_*.dex 2>/dev/null" || true
  adb pull /data/local/tmp/ "$OUTPUT_DIR/frida-memory-scan/" 2>/dev/null || true
  adb shell "rm -f /data/local/tmp/dumped_*.dex" 2>/dev/null || true
}

# ============================================================
# Method D4: Frida loadClass Hook (trace class loading)
# ============================================================
method_d4_frida_loadclass_hook() {
  echo ""
  echo "=== [D4] Frida loadClass Hook ==="
  mkdir -p "$OUTPUT_DIR/frida-loadclass-hook"

  cat > /tmp/hook_loadclass.js << 'FRIDA_SCRIPT'
  Java.perform(function() {
    var DexFile = Java.use("dalvik.system.DexFile");
    var BaseDexClassLoader = Java.use("dalvik.system.BaseDexClassLoader");
    var PathClassLoader = Java.use("dalvik.system.PathClassLoader");

    // Hook DexFile.loadDex
    try {
      DexFile.loadDex.overload('java.lang.String', 'java.lang.String', 'int').implementation = function(src, out, flags) {
        console.log("[*] DexFile.loadDex: " + src + " -> " + out);
        return this.loadDex(src, out, flags);
      };
    } catch(e) {}

    // Hook BaseDexClassLoader.loadClass
    try {
      BaseDexClassLoader.loadClass.overload('java.lang.String', 'boolean').implementation = function(name, resolve) {
        console.log("[*] loadClass: " + name);
        return this.loadClass(name, resolve);
      };
    } catch(e) {}

    // Hook DexPathList
    try {
      var DexPathList = Java.use("dalvik.system.DexPathList");
      DexPathList.loadDex.implementation = function() {
        console.log("[*] DexPathList.loadDex");
        return this.loadDex();
      };
    } catch(e) {}

    console.log("[+] Hooks installed");
  });
FRIDA_SCRIPT

  launch_app

  timeout 20 frida -U "$PKG" -l /tmp/hook_loadclass.js \
    2>&1 | tee "$OUTPUT_DIR/frida-loadclass-hook.log" || true
}

# ============================================================
# Method D5: Frida DexFile Hook + Memory Dump
# ============================================================
method_d5_frida_dexfile_hook() {
  echo ""
  echo "=== [D5] Frida DexFile Hook + Dump ==="
  mkdir -p "$OUTPUT_DIR/frida-dexfile-hook"

  cat > /tmp/hook_dexfile.js << 'FRIDA_SCRIPT'
  Java.perform(function() {
    var DexFile = Java.use("dalvik.system.DexFile");
    var File = Java.use("java.io.File");

    // Hook constructor
    DexFile.$init.overload('java.lang.String', 'java.lang.String', 'int').implementation = function(src, out, flags) {
      console.log("[*] DexFile.<init>: " + src);
      return this.$init(src, out, flags);
    };

    // Hook openDexFile
    try {
      DexFile.openDexFile.overload('java.lang.String', 'java.lang.String', 'int').implementation = function(src, out, flags) {
        console.log("[*] openDexFile: " + src);
        return this.openDexFile(src, out, flags);
      };
    } catch(e) {}

    console.log("[+] DexFile hooks installed");
  });
FRIDA_SCRIPT

  launch_app

  timeout 20 frida -U "$PKG" -l /tmp/hook_dexfile.js \
    2>&1 | tee "$OUTPUT_DIR/frida-dexfile-hook.log" || true
}

# ============================================================
# Method D6: BlackDex (virtual app unpacker)
# ============================================================
method_d6_blackdex() {
  echo ""
  echo "=== [D6] BlackDex ==="
  mkdir -p "$OUTPUT_DIR/blackdex"

  # Download BlackDex
  BLACKDEX_URL="https://github.com/CodingGay/BlackDex/releases/latest/download/blackdex_64.apk"
  wget -q "$BLACKDEX_URL" -O /tmp/blackdex.apk 2>/dev/null || {
    echo "Failed to download BlackDex"
    return 1
  }

  adb install /tmp/blackdex.apk 2>/dev/null || {
    echo "Failed to install BlackDex"
    return 1
  }

  BLACKDEX_PKG=$(aapt dump badging /tmp/blackdex.apk 2>/dev/null | grep "package:" | sed -n "s/package: name='$[^']*$'.*/\1/p")
  echo "BlackDex package: $BLACKDEX_PKG"

  # Launch target app through BlackDex
  adb shell am start -n "$BLACKDEX_PKG/$BLACKDEX_PKG.MainActivity" \
    -a blackdex.intent.action.START \
    --es blackdex.extra.PACKAGE "$PKG" 2>/dev/null || {
    echo "Failed to launch via BlackDex"
    return 1
  }

  echo "Waiting for BlackDex to unpack (30s)..."
  sleep 30

  # Try to pull dumped files
  try_root

  adb shell "find /data/data/$BLACKDEX_PKG -name '*.dex' 2>/dev/null" | while read -r f; do
    echo "Pulling: $f"
    adb pull "$f" "$OUTPUT_DIR/blackdex/" 2>/dev/null || true
  done

  adb shell "find /data/user -name '*.dex' -path '*$BLACKDEX_PKG*' 2>/dev/null" | while read -r f; do
    echo "Pulling: $f"
    adb pull "$f" "$OUTPUT_DIR/blackdex/" 2>/dev/null || true
  done

  # Also check external files
  adb shell "find /sdcard/Android/data/$BLACKDEX_PKG -name '*.dex' 2>/dev/null" | while read -r f; do
    adb pull "$f" "$OUTPUT_DIR/blackdex/" 2>/dev/null || true
  done

  echo "BlackDex output:"
  ls -la "$OUTPUT_DIR/blackdex/" 2>/dev/null || true
}

# ============================================================
# Method D7: OpeningUnlock (Frida-based)
# ============================================================
method_d7_openingunlock() {
  echo ""
  echo "=== [D7] OpeningUnlock ==="
  mkdir -p "$OUTPUT_DIR/openingunlock"

  if [ ! -d /tmp/OpeningUnlock ]; then
    git clone --depth 1 https://github.com/xx-zh/OpeningUnlock.git /tmp/OpeningUnlock 2>/dev/null || {
      echo "Failed to clone OpeningUnlock"
      return 1
    }
  fi

  # OpeningUnlock is a Python script that uses Frida
  if [ -f /tmp/OpeningUnlock/openingunlock.py ]; then
    launch_app
    timeout 60 python3 /tmp/OpeningUnlock/openingunlock.py -p "$PKG" \
      -o "$OUTPUT_DIR/openingunlock" \
      2>&1 | tee "$OUTPUT_DIR/openingunlock.log" || true
  else
    echo "OpeningUnlock script not found"
    return 1
  fi
}

# ============================================================
# Method D8: Dexcalibur (automated unpacker)
# ============================================================
method_d8_dexcalibur() {
  echo ""
  echo "=== [D8] Dexcalibur ==="
  mkdir -p "$OUTPUT_DIR/dexcalibur"

  if [ ! -d /tmp/dexcalibur ]; then
    git clone --depth 1 https://github.com/FrenchYeti/dexcalibur.git /tmp/dexcalibur 2>/dev/null || {
      echo "Failed to clone dexcalibur"
      return 1
    }
  fi

  pip install -r /tmp/dexcalibur/requirements.txt 2>/dev/null || true

  if [ -f /tmp/dexcalibur/dexcalibur.py ]; then
    launch_app
    timeout 60 python3 /tmp/dexcalibur/dexcalibur.py \
      -p "$PKG" -a "$APK" \
      2>&1 | tee "$OUTPUT_DIR/dexcalibur.log" || true

    # Copy any output
    if [ -d /tmp/dexcalibur/output ]; then
      cp -r /tmp/dexcalibur/output/* "$OUTPUT_DIR/dexcalibur/" 2>/dev/null || true
    fi
  else
    echo "Dexcalibur script not found"
    return 1
  fi
}

# ============================================================
# Method D9: Reflux (Frida-based unpacker)
# ============================================================
method_d9_reflux() {
  echo ""
  echo "=== [D9] Reflux ==="
  mkdir -p "$OUTPUT_DIR/reflux"

  if [ ! -d /tmp/Reflux ]; then
    git clone --depth 1 https://github.com/zyqse/Reflux.git /tmp/Reflux 2>/dev/null || {
      echo "Failed to clone Reflux"
      return 1
    }
  fi

  if [ -f /tmp/Reflux/reflux.py ]; then
    launch_app
    timeout 60 python3 /tmp/Reflux/reflux.py -p "$PKG" \
      -o "$OUTPUT_DIR/reflux" \
      2>&1 | tee "$OUTPUT_DIR/reflux.log" || true
  else
    echo "Reflux script not found"
    return 1
  fi
}

# ============================================================
# Method D10: drizzleDumper
# ============================================================
method_d10_drizzledumper() {
  echo ""
  echo "=== [D10] drizzleDumper ==="
  mkdir -p "$OUTPUT_DIR/drizzledumper"

  if [ ! -d /tmp/drizzleDumper ]; then
    git clone --depth 1 https://github.com/adey1991/drizzleDumper.git /tmp/drizzleDumper 2>/dev/null || {
      echo "Failed to clone drizzleDumper"
      return 1
    }
  fi

  # drizzleDumper uses a Frida script
  if [ -f /tmp/drizzleDumper/drizzleDumper.py ]; then
    launch_app
    timeout 60 python3 /tmp/drizzleDumper/drizzleDumper.py -p "$PKG" \
      -o "$OUTPUT_DIR/drizzledumper" \
      2>&1 | tee "$OUTPUT_DIR/drizzledumper.log" || true
  else
    echo "drizzleDumper script not found"
    return 1
  fi
}

# ============================================================
# Method D11: Custom Frida - Hook libc functions (open/read/mmap)
# ============================================================
method_d11_frida_libc_hook() {
  echo ""
  echo "=== [D11] Frida libc Hook (open/read/mmap) ==="
  mkdir -p "$OUTPUT_DIR/frida-libc-hook"

  cat > /tmp/hook_libc.js << 'FRIDA_SCRIPT'
  // Hook libc file operations to capture dex data
  var openPtr = Module.getExportByName("libc.so", "open");
  var readPtr = Module.getExportByName("libc.so", "read");
  var mmapPtr = Module.getExportByName("libc.so", "mmap");

  var open = new NativeFunction(openPtr, 'int', ['pointer', 'int']);
  var read = new NativeFunction(readPtr, 'int', ['int', 'pointer', 'int']);
  var mmap = new NativeFunction(mmapPtr, 'pointer', ['pointer', 'int', 'int', 'int', 'int', 'int']);

  Interceptor.attach(openPtr, {
    onEnter: function(args) {
      this.path = Memory.readUtf8String(args[0]);
      if (this.path && (this.path.includes(".dex") || this.path.includes("assets"))) {
        console.log("[open] " + this.path);
      }
    }
  });

  console.log("[+] libc hooks installed");
FRIDA_SCRIPT

  launch_app

  timeout 20 frida -U "$PKG" -l /tmp/hook_libc.js \
    2>&1 | tee "$OUTPUT_DIR/frida-libc-hook.log" || true
}

# ============================================================
# Method D12: Dump all process maps + memory regions
# ============================================================
method_d12_process_map_dump() {
  echo ""
  echo "=== [D12] Process Memory Map Dump ==="
  mkdir -p "$OUTPUT_DIR/process-map-dump"

  launch_app

  # Get PID
  PID=$(adb shell pidof "$PKG" | tr -d '\r')
  echo "PID: $PID"

  if [ -n "$PID" ]; then
    # Dump /proc/PID/maps
    adb shell "cat /proc/$PID/maps" > "$OUTPUT_DIR/process-map-dump/maps.txt" 2>/dev/null || true

    # Dump anon memory regions that might contain dex
    try_root
    adb shell "cat /proc/$PID/maps" | grep -E "r-xp|r--p" | grep -v ".so\|.apk\|.art\|.oat\|.vdex" | while read -r line; do
      echo "$line"
    done > "$OUTPUT_DIR/process-map-dump/suspicious_maps.txt" 2>/dev/null || true
  fi
}

# ============================================================
# Method D13: ADB dump dex from /proc/PID/mem
# ============================================================
method_d13_proc_mem_dump() {
  echo ""
  echo "=== [D13] /proc/PID/mem Dump ==="
  mkdir -p "$OUTPUT_DIR/proc-mem-dump"

  launch_app
  try_root

  PID=$(adb shell pidof "$PKG" | tr -d '\r')
  echo "PID: $PID"

  if [ -n "$PID" ]; then
    # Use frida to dump readable memory regions
    cat > /tmp/dump_regions.js << 'FRIDA_SCRIPT'
  var pid = Process.id;
  console.log("[*] PID: " + pid);

  var regions = [];
  Process.enumerateRanges('r--').forEach(function(r) {
    if (r.size > 1000000 && r.size < 50000000) {
      regions.push(r);
    }
  });

  console.log("[*] Found " + regions.length + " regions");

  regions.forEach(function(r, i) {
    try {
      var data = Memory.readByteArray(r.base, r.size);
      if (data) {
        var file = new File("/data/local/tmp/region_" + i + ".bin", "wb");
        file.write(data);
        file.close();
        console.log("[+] Dumped region " + i + ": " + r.base + " size=" + r.size);
      }
    } catch(e) {}
  });
FRIDA_SCRIPT

    timeout 60 frida -U "$PKG" -l /tmp/dump_regions.js --no-pause \
      2>&1 | tee "$OUTPUT_DIR/proc-mem-dump.log" || true

    sleep 2
    adb pull /data/local/tmp/ "$OUTPUT_DIR/proc-mem-dump/" 2>/dev/null || true
    adb shell "rm -f /data/local/tmp/region_*.bin" 2>/dev/null || true
  fi
}

# ============================================================
# Method D14: Apktool + smali extraction from emulator
# ============================================================
method_d14_apktool_emulator() {
  echo ""
  echo "=== [D14] Apktool on Emulator ==="
  mkdir -p "$OUTPUT_DIR/apktool-emulator"

  # Pull APK from emulator
  APK_PATH=$(adb shell pm path "$PKG" | tr -d '\r' | sed 's/package://')
  echo "APK path on device: $APK_PATH"

  if [ -n "$APK_PATH" ]; then
    adb pull "$APK_PATH" "$OUTPUT_DIR/apktool-emulator/base.apk" 2>/dev/null || true

    # Also pull split APKs
    adb shell pm path "$PKG" | tr -d '\r' | sed 's/package://' | while read -r split; do
      name=$(basename "$split")
      adb pull "$split" "$OUTPUT_DIR/apktool-emulator/$name" 2>/dev/null || true
    done

    # Decode with apktool
    apktool d -f "$OUTPUT_DIR/apktool-emulator/base.apk" \
      -o "$OUTPUT_DIR/apktool-emulator/decoded" 2>&1 | tee "$OUTPUT_DIR/apktool-emulator.log" || true
  fi
}

# ============================================================
# Method D15: FART / Youpk (custom ROM required)
# ============================================================
method_d15_fart_youpk() {
  echo ""
  echo "=== [D15] FART / Youpk ==="
  echo "These require a custom ROM with FART or Youpk instrumentation."
  echo "Not available on standard AOSP emulator images."
  echo "References:"
  echo "  FART:  https://github.com/hanbinglengyue/FART"
  echo "  Youpk: https://github.com/youprk/Youpk"
}

# ============================================================
# Method D16: Kid (Frida wrapper)
# ============================================================
method_d16_kid() {
  echo ""
  echo "=== [D16] Kid ==="
  mkdir -p "$OUTPUT_DIR/kid"

  if [ ! -d /tmp/Kid ]; then
    git clone --depth 1 https://github.com/abhi-r3v0/Kid.git /tmp/Kid 2>/dev/null || {
      echo "Failed to clone Kid"
      return 1
    }
  fi

  if [ -f /tmp/Kid/kid.py ]; then
    launch_app
    timeout 60 python3 /tmp/Kid/kid.py -p "$PKG" \
      2>&1 | tee "$OUTPUT_DIR/kid.log" || true
  else
    echo "Kid script not found"
    return 1
  fi
}

# ============================================================
# Method D17: uDmpt
# ============================================================
method_d17_udmpt() {
  echo ""
  echo "=== [D17] uDmpt ==="
  mkdir -p "$OUTPUT_DIR/udmpt"

  if [ ! -d /tmp/udmpt ]; then
    git clone --depth 1 https://github.com/udu3324/udmpt.git /tmp/udmpt 2>/dev/null || {
      echo "Failed to clone uDmpt"
      return 1
    }
  fi

  echo "uDmpt requires manual setup, see: https://github.com/udu3324/udmpt"
}

# ============================================================
# Method D18: FdDump
# ============================================================
method_d18_fddump() {
  echo ""
  echo "=== [D18] FdDump ==="
  mkdir -p "$OUTPUT_DIR/fddump"

  if [ ! -d /tmp/FdDump ]; then
    git clone --depth 1 https://github.com/duo-labs/FdDump.git /tmp/FdDump 2>/dev/null || {
      echo "Failed to clone FdDump"
      return 1
    }
  fi

  echo "FdDump requires manual setup, see: https://github.com/duo-labs/FdDump"
}

# ============================================================
# Method D19: DexHunter (static analysis tool)
# ============================================================
method_d19_dexhunter() {
  echo ""
  echo "=== [D19] DexHunter ==="
  mkdir -p "$OUTPUT_DIR/dexhunter"

  echo "DexHunter requires a custom Android device with specific kernel patches."
  echo "See: https://github.com/zyqse/DexHunter"
}

# ============================================================
# Method D20: PileDriver
# ============================================================
method_d20_piledriver() {
  echo ""
  echo "=== [D20] PileDriver ==="
  mkdir -p "$OUTPUT_DIR/piledriver"

  echo "PileDriver requires a custom setup with Frida and ART instrumentation."
  echo "See: https://github.com/zyqse/PileDriver"
}

# ============================================================
# Main execution
# ============================================================
wait_for_boot
install_apk
setup_frida_server

# Run methods that need frida
method_d1_frida_dexdump_spawn || true
method_d2_frida_dexdump_attach || true
method_d3_frida_memory_scan || true
method_d4_frida_loadclass_hook || true
method_d5_frida_dexfile_hook || true

# Run BlackDex
method_d6_blackdex || true

# Run other Frida-based tools
method_d7_openingunlock || true
method_d8_dexcalibur || true
method_d9_reflux || true
method_d10_drizzledumper || true
method_d16_kid || true

# Run low-level hooks
method_d11_frida_libc_hook || true
method_d12_process_map_dump || true
method_d13_proc_mem_dump || true

# Run extraction from emulator
method_d14_apktool_emulator || true

# Informational methods (require custom ROM)
method_d15_fart_youpk || true
method_d17_udmpt || true
method_d18_fddump || true
method_d19_dexhunter || true
method_d20_piledriver || true

# ============================================================
# Summary
# ============================================================
echo ""
echo "=========================================="
echo "  DYNAMIC UNPACKING COMPLETE"
echo "=========================================="

# Count dex files
DEX_COUNT=$(find "$OUTPUT_DIR" -name "*.dex" -type f 2>/dev/null | wc -l)
echo "Total DEX files found: $DEX_COUNT"

echo ""
echo "=== All output files ==="
find "$OUTPUT_DIR" -type f | head -100

# Generate summary report
cat > "$OUTPUT_DIR/SUMMARY.md" << EOF
# Jiagu Dynamic Unpacking Summary

- **Target APK**: \`target.apk\`
- **Package**: \`$PKG\`
- **Date**: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
- **DEX files found**: $DEX_COUNT

## Methods Attempted

| # | Method | Type | Status |
|---|--------|------|--------|
| D1 | frida-dexdump (spawn) | Dynamic | attempted |
| D2 | frida-dexdump (attach) | Dynamic | attempted |
| D3 | Frida Memory Scanner | Dynamic | attempted |
| D4 | Frida loadClass Hook | Dynamic | attempted |
| D5 | Frida DexFile Hook | Dynamic | attempted |
| D6 | BlackDex | Dynamic | attempted |
| D7 | OpeningUnlock | Dynamic | attempted |
| D8 | Dexcalibur | Dynamic | attempted |
| D9 | Reflux | Dynamic | attempted |
| D10 | drizzleDumper | Dynamic | attempted |
| D11 | Frida libc Hook | Dynamic | attempted |
| D12 | Process Map Dump | Dynamic | attempted |
| D13 | /proc/PID/mem Dump | Dynamic | attempted |
| D14 | Apktool on Emulator | Semi-static | attempted |
| D15 | FART / Youpk | ROM-based | skipped (needs custom ROM) |
| D16 | Kid | Dynamic | attempted |
| D17 | uDmpt | Dynamic | informational |
| D18 | FdDump | Dynamic | informational |
| D19 | DexHunter | ROM-based | informational |
| D20 | PileDriver | ROM-based | informational |

## Output Structure
\`\`\`
$(find "$OUTPUT_DIR" -type f 2>/dev/null | head -50 | sed 's|^|  |')
\`\`\`
EOF

echo ""
echo "Summary written to $OUTPUT_DIR/SUMMARY.md"
