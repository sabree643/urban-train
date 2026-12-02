setTimeout(function() {
  var count = 0;
  Process.enumerateRanges('r--').forEach(function(r) {
    if (r.size < 100000 || r.size > 50000000) return;
    try {
      if (Memory.readUtf8String(r.base, 4) === 'dex\n') {
        count++;
        var f = new File('/data/local/tmp/d_' + count + '.dex', 'wb');
        f.write(Memory.readByteArray(r.base, r.size));
        f.close();
        console.log('Found DEX at ' + r.base);
      }
    } catch(e) {}
  });
  console.log('Total: ' + count);
}, 15000);