Java.perform(function() {
  console.log("[*] Anti-detect script loaded");
  
  // Hide root
  try {
    var File = Java.use("java.io.File");
    File.exists.implementation = function() {
      var path = this.getAbsolutePath();
      if (path.indexOf("su") !== -1 || path.indexOf("magisk") !== -1 || path.indexOf("frida") !== -1) {
        return false;
      }
      return this.exists();
    };
  } catch(e) {}
  
  // Hide emulator
  try {
    var Build = Java.use("android.os.Build");
    Build.MODEL.value = "Pixel 3";
    Build.MANUFACTURER.value = "Google";
    Build.BRAND.value = "google";
    Build.PRODUCT.value = "sargo";
    Build.DEVICE.value = "sargo";
  } catch(e) {}
  
  console.log("[+] Hooks installed");
});

// Memory dump after delay
setTimeout(function() {
  console.log("[*] Scanning memory...");
  var count = 0;
  Process.enumerateRanges('r--').forEach(function(r) {
    if (r.size < 100000 || r.size > 50000000) return;
    try {
      if (Memory.readUtf8String(r.base, 4) === 'dex\n') {
        count++;
        var f = new File('/data/local/tmp/dex_' + count + '.dex', 'wb');
        f.write(Memory.readByteArray(r.base, r.size));
        f.close();
        console.log('[+] DEX found at ' + r.base);
      }
    } catch(e) {}
  });
  console.log('[*] Total DEX: ' + count);
}, 20000);
