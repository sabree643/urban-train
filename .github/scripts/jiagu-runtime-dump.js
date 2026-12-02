'use strict';

const seen = {};
const patterns = [
  { name: 'dex', pattern: '64 65 78 0a ?? ?? ?? 00' },
  { name: 'compact-dex', pattern: '63 64 65 78 30 30 31 00' }
];

function reportModules() {
  try {
    Process.enumerateModules().forEach(function (m) {
      if (/jiagu|djiagu/i.test(m.name) && !seen['module:' + m.name]) {
        seen['module:' + m.name] = true;
        send({ type: 'module', name: m.name, base: m.base.toString(), path: m.path });
      }
    });
  } catch (e) {
    send({ type: 'warning', message: 'module enumeration: ' + e });
  }
}

function scanOnce() {
  reportModules();
  let ranges = [];
  ['r--', 'rw-', 'r-x', 'rwx'].forEach(function (p) {
    try {
      ranges = ranges.concat(Process.enumerateRanges({ protection: p, coalesce: false }));
    } catch (e) {
      send({ type: 'warning', message: 'range enumeration ' + p + ': ' + e });
    }
  });

  let scanned = 0;
  ranges.forEach(function (r) {
    if (r.size < 0x70) return;
    const chunkSize = 8 * 1024 * 1024;
    for (let off = 0; off < r.size; off += chunkSize) {
      const len = Math.min(chunkSize, r.size - off);
      patterns.forEach(function (p) {
        try {
          const hits = Memory.scanSync(r.base.add(off), len, p.pattern);
          hits.forEach(function (hit) {
            const key = hit.address.toString();
            if (seen[key]) return;
            try {
              const size = hit.address.add(0x20).readU32();
              if (size < 0x70 || size > 64 * 1024 * 1024) return;
              if (hit.address.add(size).compare(r.base.add(r.size)) > 0) return;
              const bytes = hit.address.readByteArray(size);
              seen[key] = true;
              send({ type: 'dex', format: p.name, address: key, size: size }, bytes);
            } catch (e) {
              send({ type: 'warning', message: 'candidate read failed at ' + key + ': ' + e });
            }
          });
        } catch (e) {
          // Some mappings can change while the app is running.
        }
      });
      scanned++;
    }
  });
  send({ type: 'scan', ranges: ranges.length, chunks: scanned });
}

send({ type: 'ready', pid: Process.id, arch: Process.arch });
setInterval(scanOnce, 2500);
