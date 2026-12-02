#!/usr/bin/env python3
import json
import os
import re
import subprocess
import sys
import time
import zipfile

import frida

APK = "target.apk"
OUT = "dump_output"
RUNTIME = os.path.join(OUT, "runtime_dex")
STATIC = os.path.join(OUT, "static")
os.makedirs(RUNTIME, exist_ok=True)
os.makedirs(STATIC, exist_ok=True)

def run(cmd):
    return subprocess.check_output(cmd, text=True, stderr=subprocess.STDOUT).strip()

print("=== Static APK inspection ===")
with zipfile.ZipFile(APK) as z:
    names = z.namelist()
    dex_names = sorted(n for n in names if re.fullmatch(r"classes(\d*)\.dex", n))
    native_names = sorted(n for n in names if n.startswith("lib/") and n.endswith(".so"))
    for name in dex_names:
        target = os.path.join(STATIC, os.path.basename(name))
        with open(target, "wb") as f:
            f.write(z.read(name))
        print("Saved embedded DEX:", name)
    for name in names:
        if name.startswith("assets/") and re.search(r"jiagu|\.jgapp", name, re.I):
            print("Jiagu-related asset:", name)
    for name in names:
        if name.startswith("assets/libjiagu") and name.endswith(".so"):
            target = os.path.join(STATIC, os.path.basename(name))
            with open(target, "wb") as f:
                f.write(z.read(name))
            print("Saved Jiagu native library:", name)

print("Embedded DEX files:", dex_names)
print("Native library entries:", native_names)
packages = [x.split(":", 1)[1] for x in run(["adb", "shell", "pm", "list", "packages", "-3"]).splitlines() if x.startswith("package:")]
if len(packages) != 1:
    raise RuntimeError("Expected exactly one third-party package on this clean emulator; found: " + repr(packages))
package = packages[0]
if package.lower() == "com.phonepe.spoof" or "phonepe" in package.lower():
    raise SystemExit("Safety stop: this APK identifies as a PhonePe-spoof package. Runtime DEX extraction is disabled; use static defensive review only.")
with open(os.path.join(OUT, "app-analysis.json"), "w") as f:
    json.dump({"package": package, "embedded_dex": dex_names, "native_libraries": native_names}, f, indent=2)
print("Detected package:", package)

print("=== Attach Frida before app startup ===")
device = frida.get_usb_device(timeout=20)
pid = device.spawn([package])
session = device.attach(pid)
with open(".github/scripts/jiagu-runtime-dump.js", "r", encoding="utf-8") as f:
    source = f.read()
script = session.create_script(source)
counter = {"dex": 0}

def on_message(message, data):
    if message.get("type") == "send":
        payload = message.get("payload", {})
        kind = payload.get("type")
        if kind == "dex" and data:
            counter["dex"] += 1
            name = "runtime-%03d-%s.dex" % (counter["dex"], payload.get("format", "dex"))
            path = os.path.join(RUNTIME, name)
            with open(path, "wb") as out:
                out.write(data)
            print("DEX_CAPTURED", path, "size=", len(data), "address=", payload.get("address"))
        elif kind == "module":
            print("JIAGU_MODULE", payload)
        elif kind in ("ready", "scan", "warning"):
            print("FRIDA", payload)
    elif message.get("type") == "error":
        print("FRIDA_SCRIPT_ERROR", message.get("stack", message))

script.on("message", on_message)
script.load()
device.resume(pid)
print("App resumed; monitoring memory for 120 seconds.")
try:
    time.sleep(120)
finally:
    try:
        session.detach()
    except Exception:
        pass

print("Runtime DEX files captured:", counter["dex"])
if counter["dex"] == 0:
    print("No in-memory DEX signature was captured during this run.")
