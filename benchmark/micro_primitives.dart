import 'dart:convert';
import 'dart:typed_data';

// Micro-benchmarks for Dart VM / AOT primitives used in JSON decoding.
// Measures real throughput before designing the decoder hot loops.

int _sink = 0;

final Uint8List _stringStopLut = Uint8List(256)
  ..fillRange(0, 0x20, 1) // control chars
  ..[0x22] = 1 // '"'
  ..[0x5C] = 1 // '\'
  ..fillRange(0x80, 256, 1); // non-ASCII UTF-8

double _benchOpsPerSec(
  int workUnits,
  int Function() fn, {
  int warmupMs = 150,
  int measureMs = 500,
}) {
  final warm = Stopwatch()..start();
  while (warm.elapsedMilliseconds < warmupMs) {
    _sink ^= fn();
  }

  var ops = 0;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < measureMs) {
    _sink ^= fn();
    ops++;
  }
  sw.stop();
  return (ops * workUnits) / (sw.elapsedMicroseconds / 1e6);
}

void _benchAsciiStringSlicing() {
  print('=== 1. ASCII String Creation from Uint8List (M strings/s) ===');
  const lengths = [8, 24, 128];
  for (final len in lengths) {
    final buf = Uint8List(len * 1024);
    for (var i = 0; i < buf.length; i++) {
      buf[i] = 0x61 + (i % 26); // 'a'..'z'
    }

    final fromCharCodes = _benchOpsPerSec(1024, () {
      var acc = 0;
      for (var i = 0; i < 1024; i++) {
        final s = String.fromCharCodes(buf, i * len, (i + 1) * len);
        acc += s.length;
      }
      return acc;
    });

    final utf8Sublist = _benchOpsPerSec(1024, () {
      var acc = 0;
      for (var i = 0; i < 1024; i++) {
        final s = utf8.decode(Uint8List.sublistView(buf, i * len, (i + 1) * len));
        acc += s.length;
      }
      return acc;
    });

    final latin1Sublist = _benchOpsPerSec(1024, () {
      var acc = 0;
      for (var i = 0; i < 1024; i++) {
        final s = latin1.decode(Uint8List.sublistView(buf, i * len, (i + 1) * len));
        acc += s.length;
      }
      return acc;
    });

    print(
      '  len=${len.toString().padRight(4)} '
      'fromCharCodes: ${(fromCharCodes / 1e6).toStringAsFixed(2).padLeft(6)} M/s | '
      'utf8.decode: ${(utf8Sublist / 1e6).toStringAsFixed(2).padLeft(6)} M/s | '
      'latin1.decode: ${(latin1Sublist / 1e6).toStringAsFixed(2).padLeft(6)} M/s',
    );
  }
  print('');
}

void _benchStringScanning() {
  print('=== 2. ASCII String Scanning (GB/s) ===');
  const lengths = [12, 64, 512];
  for (final len in lengths) {
    final stride = len + 1;
    final count = 4096;
    final buf = Uint8List(stride * count);
    for (var i = 0; i < count; i++) {
      final base = i * stride;
      for (var j = 0; j < len; j++) {
        buf[base + j] = 0x61 + (j % 26);
      }
      buf[base + len] = 0x22; // '"'
    }
    final bd = ByteData.sublistView(buf);
    final totalBytes = count * stride;

    final byteBranch = _benchOpsPerSec(totalBytes, () {
      var sum = 0;
      final end = buf.length;
      var p = 0;
      while (p < end) {
        while (p < end) {
          final b = buf[p];
          if (b == 0x22 || b == 0x5C || b < 0x20 || b >= 0x80) break;
          p++;
        }
        sum += p;
        p++;
      }
      return sum;
    });

    final byteLut = _benchOpsPerSec(totalBytes, () {
      var sum = 0;
      final end = buf.length;
      final lut = _stringStopLut;
      var p = 0;
      while (p < end) {
        while (p < end && lut[buf[p]] == 0) {
          p++;
        }
        sum += p;
        p++;
      }
      return sum;
    });

    // 64-bit SWAR: detect any byte < 0x20, >= 0x80, == '"' (0x22), or == '\' (0x5C)
    final swar64 = _benchOpsPerSec(totalBytes, () {
      var sum = 0;
      final end = buf.length;
      final end8 = end - 8;
      final lut = _stringStopLut;
      var p = 0;
      while (p < end) {
        while (p <= end8) {
          final w = bd.getUint64(p, Endian.little);
          // Any non-ASCII (bit 7 set)
          final hi = w & 0x8080808080808080;
          // Any byte < 0x20 (for ASCII bytes, subtracting 0x20 sets high bit)
          final ctrl = (w - 0x2020202020202020) & 0x8080808080808080;
          // Any byte == 0x22
          final xq = w ^ 0x2222222222222222;
          final quote = (xq - 0x0101010101010101) & ~xq & 0x8080808080808080;
          // Any byte == 0x5C
          final xb = w ^ 0x5C5C5C5C5C5C5C5C;
          final slash = (xb - 0x0101010101010101) & ~xb & 0x8080808080808080;
          if ((hi | ctrl | quote | slash) != 0) break;
          p += 8;
        }
        while (p < end && lut[buf[p]] == 0) {
          p++;
        }
        sum += p;
        p++;
      }
      return sum;
    });

    print(
      '  len=${len.toString().padRight(4)} '
      'branch: ${(byteBranch / 1e9).toStringAsFixed(2).padLeft(5)} GB/s | '
      'LUT: ${(byteLut / 1e9).toStringAsFixed(2).padLeft(5)} GB/s | '
      'SWAR64: ${(swar64 / 1e9).toStringAsFixed(2).padLeft(5)} GB/s',
    );
  }
  print('');
}

const List<double> _pow10 = [
  1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13,
  1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

void _benchNumbers() {
  print('=== 3. Number Parsing (M numbers/s) ===');

  // Integers
  final intInputs = [
    for (var i = 0; i < 1024; i++) '${100000 + i * 37}',
  ];
  final intJoined = Uint8List.fromList(utf8.encode('${intInputs.join(',')},'));

  final intStd = _benchOpsPerSec(1024, () {
    var sum = 0;
    var p = 0;
    final len = intJoined.length;
    while (p < len) {
      final start = p;
      while (intJoined[p] != 0x2C) {
        p++;
      }
      sum += int.parse(String.fromCharCodes(intJoined, start, p));
      p++;
    }
    return sum;
  });

  final intInline = _benchOpsPerSec(1024, () {
    var sum = 0;
    var p = 0;
    final len = intJoined.length;
    while (p < len) {
      var v = 0;
      while (true) {
        final d = intJoined[p] ^ 0x30;
        if (d > 9) break;
        v = v * 10 + d;
        p++;
      }
      sum += v;
      p++;
    }
    return sum;
  });

  print(
    '  int64     '
    'int.parse(slice): ${(intStd / 1e6).toStringAsFixed(2).padLeft(6)} M/s | '
    'inline loop: ${(intInline / 1e6).toStringAsFixed(2).padLeft(6)} M/s',
  );

  // Floats (GeoJSON-like coordinates)
  final floatInputs = [
    for (var i = 0; i < 1024; i++) (-120.123456 + i * 0.0173).toStringAsFixed(6),
  ];
  final floatJoined =
      Uint8List.fromList(utf8.encode('${floatInputs.join(',')},'));

  final floatStd = _benchOpsPerSec(1024, () {
    var sum = 0.0;
    var p = 0;
    final len = floatJoined.length;
    while (p < len) {
      final start = p;
      while (floatJoined[p] != 0x2C) {
        p++;
      }
      sum += double.parse(String.fromCharCodes(floatJoined, start, p));
      p++;
    }
    return sum.toInt();
  });

  final floatClinger = _benchOpsPerSec(1024, () {
    var sum = 0.0;
    var p = 0;
    final len = floatJoined.length;
    while (p < len) {
      var neg = false;
      if (floatJoined[p] == 0x2D) {
        neg = true;
        p++;
      }
      var mantissa = 0;
      var fracDigits = 0;
      while (true) {
        final d = floatJoined[p] ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        p++;
      }
      if (floatJoined[p] == 0x2E) {
        p++;
        while (true) {
          final d = floatJoined[p] ^ 0x30;
          if (d > 9) break;
          mantissa = mantissa * 10 + d;
          fracDigits++;
          p++;
        }
      }
      final val = mantissa / _pow10[fracDigits];
      sum += neg ? -val : val;
      p++;
    }
    return sum.toInt();
  });

  print(
    '  float64   '
    'double.parse:     ${(floatStd / 1e6).toStringAsFixed(2).padLeft(6)} M/s | '
    'Clinger fast: ${(floatClinger / 1e6).toStringAsFixed(2).padLeft(6)} M/s',
  );
  print('');
}

void _benchKeyCache() {
  print('=== 4. Repeated Key Decode + Map Insert (M keys/s) ===');
  const keys = [
    'id',
    'type',
    'user_id',
    'status',
    'created_at',
    'amount',
    'retries',
    'archived',
    'note',
  ];
  final offsets = <int>[];
  final lengths = <int>[];
  final raw = BytesBuilder();
  for (final k in keys) {
    offsets.add(raw.length);
    final b = utf8.encode(k);
    lengths.add(b.length);
    raw.add(b);
  }
  final buf = raw.toBytes();

  // Baseline: fresh String.fromCharCodes on every key + insert into Map
  final freshInsert = _benchOpsPerSec(keys.length * 200, () {
    var total = 0;
    for (var rep = 0; rep < 200; rep++) {
      final map = <String, dynamic>{};
      for (var i = 0; i < keys.length; i++) {
        final s = offsets[i];
        final key = String.fromCharCodes(buf, s, s + lengths[i]);
        map[key] = i;
      }
      total += map.length;
    }
    return total;
  });

  // Direct-mapped 256-slot FNV-1a key cache + insert into Map
  final cacheKeys = List<String?>.filled(256, null);
  final cacheHashes = Int32List(256);

  final cachedInsert = _benchOpsPerSec(keys.length * 200, () {
    var total = 0;
    for (var rep = 0; rep < 200; rep++) {
      final map = <String, dynamic>{};
      for (var i = 0; i < keys.length; i++) {
        final s = offsets[i];
        final len = lengths[i];
        final end = s + len;
        var h = 2166136261;
        for (var j = s; j < end; j++) {
          h = ((h ^ buf[j]) * 16777619) & 0x7fffffff;
        }
        final slot = h & 255;
        String? hit = cacheKeys[slot];
        if (hit != null && cacheHashes[slot] == h && hit.length == len) {
          var match = true;
          for (var j = 0; j < len; j++) {
            if (hit.codeUnitAt(j) != buf[s + j]) {
              match = false;
              break;
            }
          }
          if (!match) hit = null;
        } else {
          hit = null;
        }
        if (hit == null) {
          hit = String.fromCharCodes(buf, s, end);
          cacheKeys[slot] = hit;
          cacheHashes[slot] = h;
        }
        map[hit] = i;
      }
      total += map.length;
    }
    return total;
  });

  // Packed 64-bit exact-word cache for keys <= 8 bytes (0 comparison loops),
  // fallback to fresh String for longer keys.
  final fastKeys = List<String?>.filled(256, null);
  final fastWords = Int64List(256);
  final fastLens = Uint8List(256);

  final packedCachedInsert = _benchOpsPerSec(keys.length * 200, () {
    var total = 0;
    for (var rep = 0; rep < 200; rep++) {
      final map = <String, dynamic>{};
      for (var i = 0; i < keys.length; i++) {
        final s = offsets[i];
        final len = lengths[i];
        String key;
        if (len <= 8) {
          var w = 0;
          for (var j = 0; j < len; j++) {
            w = (w << 8) | buf[s + j];
          }
          final slot = ((w * 0x9E3779B97F4A7C15) >>> 56) & 255;
          final hit = fastKeys[slot];
          if (hit != null && fastWords[slot] == w && fastLens[slot] == len) {
            key = hit;
          } else {
            key = String.fromCharCodes(buf, s, s + len);
            fastKeys[slot] = key;
            fastWords[slot] = w;
            fastLens[slot] = len;
          }
        } else {
          key = String.fromCharCodes(buf, s, s + len);
        }
        map[key] = i;
      }
      total += map.length;
    }
    return total;
  });

  print(
    '  fresh String + Map[k]=v:        ${(freshInsert / 1e6).toStringAsFixed(2).padLeft(6)} M/s\n'
    '  FNV+compare cache + Map[k]=v:   ${(cachedInsert / 1e6).toStringAsFixed(2).padLeft(6)} M/s\n'
    '  packed-word cache + Map[k]=v:   ${(packedCachedInsert / 1e6).toStringAsFixed(2).padLeft(6)} M/s',
  );
  print('');
}

void main() {
  _benchAsciiStringSlicing();
  _benchStringScanning();
  _benchNumbers();
  _benchKeyCache();
  if (_sink == 0x7fffffff) print(_sink);
}
