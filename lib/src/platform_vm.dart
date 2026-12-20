import 'dart:typed_data';

import 'tables.dart';

const int _minPow5 = -27;
const int _maxPow5 = 27;
const int _pow5Count = _maxPow5 - _minPow5 + 1;

const int _hiBits = -9187201950435737472; // 0x8080808080808080
const int _ones = 0x0101010101010101;
const int _spaces = 0x2020202020202020;

// 32-bit Smi-safe SWAR constants (never allocate heap-boxed Mints in JIT
// and materialize cheaply on both ARM64 and x64).
const int _hi32 = 0x80808080;
const int _ones32 = 0x01010101;
const int _spaces32 = 0x20202020;

final _Pow5Table _pow5 = _Pow5Table();

final class _Pow5Table {
  _Pow5Table() {
    for (var q = _minPow5; q <= _maxPow5; q++) {
      final idx = q - _minPow5;
      if (q >= 0) {
        final p5 = BigInt.from(5).pow(q);
        final e5 = p5.bitLength - 1;
        exp[idx] = e5;
        hi[idx] = (p5 << (63 - e5)).toSigned(64).toInt();
      } else {
        final d = BigInt.from(5).pow(-q);
        final e5 = -d.bitLength;
        exp[idx] = e5;
        hi[idx] = ((BigInt.one << (63 - e5)) ~/ d).toSigned(64).toInt();
      }
    }
  }

  final Int64List hi = Int64List(_pow5Count);
  final Int32List exp = Int32List(_pow5Count);
}

/// Maps a non-zero SWAR mask (with only byte-MSBs `0x80 << (8*k)` possible)
/// to the lowest matching byte index `0..7` in O(1) without branches or tables.
@pragma('vm:prefer-inline')
int _firstByteIndex(int mask) {
  final x = (mask & -mask) >>> 7;
  return (((x - 1) & _ones) * _ones) >>> 56;
}

/// Returns bit 7 set in each byte of [w] that stops an unescaped ASCII string
/// (`< 0x20`, `>= 0x80`, `== '"'`, or `== '\\'`). Safe for lowest-byte extraction.
@pragma('vm:prefer-inline')
int _stringStopMask(int w) {
  final hi = w & _hiBits;
  final ctrl = (w - _spaces) & _hiBits;
  final xq = w ^ 0x2222222222222222;
  final quote = (xq - _ones) & ~xq & _hiBits;
  final xb = w ^ 0x5C5C5C5C5C5C5C5C;
  final slash = (xb - _ones) & ~xb & _hiBits;
  return hi | ctrl | quote | slash;
}

@pragma('vm:prefer-inline')
int _firstByteIndex32(int mask) {
  final x = (mask & -mask) >>> 7;
  return ((((x - 1) & _ones32) * _ones32) >>> 24) & 3;
}

@pragma('vm:prefer-inline')
int _stringStopMask32(int w) {
  final hi = w & _hi32;
  final ctrl = (w - _spaces32) & _hi32;
  final xq = w ^ 0x22222222;
  final quote = (xq - _ones32) & ~xq & _hi32;
  final xb = w ^ 0x5C5C5C5C;
  final slash = (xb - _ones32) & ~xb & _hi32;
  return hi | ctrl | quote | slash;
}

/// Scans forward through unescaped ASCII bytes (`0x20..0x7F` excluding `"` and `\`).
/// Uses Smi-safe 32-bit SWAR for the first 12 bytes (zero Mint boxing in JIT,
/// cheap on ARM64) and escalates to 64-bit SWAR for long strings.
@pragma('vm:prefer-inline')
int scanAsciiString(Uint8List bytes, ByteData? bd, int pos, int len) {
  if (bd != null) {
    // Fast 32-bit SWAR pass (4 bytes/step, 100% Smi) covers short API strings.
    final end4 = len - 4;
    if (pos <= end4) {
      final m0 = _stringStopMask32(bd.getUint32(pos, Endian.little));
      if (m0 != 0) return pos + _firstByteIndex32(m0);
      pos += 4;
      if (pos <= end4) {
        final m1 = _stringStopMask32(bd.getUint32(pos, Endian.little));
        if (m1 != 0) return pos + _firstByteIndex32(m1);
        pos += 4;
      }
    }
    // Escalate to 64-bit SWAR for longer strings (e.g. gsoc-2018 descriptions).
    final end8 = len - 8;
    while (pos <= end8) {
      final mask = _stringStopMask(bd.getUint64(pos, Endian.little));
      if (mask != 0) return pos + _firstByteIndex(mask);
      pos += 8;
    }
  }
  final lut = stringStopLut;
  while (pos < len && lut[bytes[pos]] == 0) {
    pos++;
  }
  return pos;
}

/// Skips JSON whitespace (`0x20`, `0x0A`, `0x0D`, `0x09`).
/// Uses cheap byte checks for 2–6 space indents and only touches 64-bit loads
/// when byte +7 is also a space.
@pragma('vm:prefer-inline')
int skipWhitespaceFast(Uint8List bytes, ByteData? bd, int pos, int len) {
  while (pos < len) {
    final b = bytes[pos];
    if (b == 0x20) {
      pos++;
      if (bd != null && pos + 8 <= len && bytes[pos + 7] == 0x20) {
        final end8 = len - 8;
        while (pos <= end8 && bd.getUint64(pos, Endian.little) == _spaces) {
          pos += 8;
        }
      }
      while (pos < len && bytes[pos] == 0x20) {
        pos++;
      }
      continue;
    }
    if (b != 0x0A && b != 0x0D && b != 0x09) break;
    pos++;
  }
  return pos;
}

/// Exact IEEE-754 double conversion via 64-bit Eisel-Lemire for 1..18 significant
/// decimal digits and `-27 <= exp10 <= 27`. Returns `null` when near a tie
/// boundary so the caller falls back to `double.parse`.
@pragma('vm:prefer-inline')
double? parseFloatEiselLemire(
  int mantissa,
  int exp10,
  bool negative,
  ByteData floatBits,
) {
  if (exp10 < _minPow5 || exp10 > _maxPow5 || mantissa <= 0) return null;

  final lz = _clz64(mantissa);
  final u = mantissa << lz; // normalized unsigned 64-bit (bit 63 == 1)
  final idx = exp10 - _minPow5;
  final h = _pow5.hi[idx];
  final e5 = _pow5.exp[idx];

  // Upper 64 bits of unsigned 64x64 -> 128-bit product u * h.
  final pHi = _mulHiU64(u, h);
  final upperBit = pHi >>> 63; // 0 or 1
  final shift = upperBit + 9; // 9 or 10
  final mask = (1 << shift) - 1;
  final low = pHi & mask;

  // True scaled value V satisfies pHi <= V < pHi + 2.
  // If low >= mask - 1, adding up to 2 could carry into bit `shift`.
  if (low >= mask - 1) return null;

  final mant54 = pHi >>> shift;
  final roundUp = mant54 & 1;
  // Exact halfway check: if roundUp == 1 and low == 0, V might equal halfway.
  if (roundUp == 1 && low == 0) return null;

  var sig = (mant54 >>> 1) + roundUp;
  var biExp = exp10 + e5 - lz + upperBit + 63 + 1023;
  if (sig == 0x0020000000000000) {
    sig = 0;
    biExp++;
  }
  if (biExp <= 0 || biExp >= 2047) return null;

  final signBit = negative ? -9223372036854775808 : 0; // 1 << 63
  final bits = signBit | (biExp << 52) | (sig & 0x000FFFFFFFFFFFFF);
  floatBits.setInt64(0, bits, Endian.host);
  return floatBits.getFloat64(0, Endian.host);
}

@pragma('vm:prefer-inline')
int _mulHiU64(int a, int b) {
  const mask32 = 0xFFFFFFFF;
  final aLo = a & mask32;
  final aHi = a >>> 32;
  final bLo = b & mask32;
  final bHi = b >>> 32;

  final p0 = aLo * bLo;
  final p1 = aLo * bHi;
  final p2 = aHi * bLo;
  final p3 = aHi * bHi;

  final mid1 = (p0 >>> 32) + (p1 & mask32) + (p2 & mask32);
  return p3 + (p1 >>> 32) + (p2 >>> 32) + (mid1 >>> 32);
}

@pragma('vm:prefer-inline')
int _clz64(int x) {
  var n = 0;
  if ((x & 0xFFFFFFFF00000000) == 0) {
    n += 32;
    x <<= 32;
  }
  if ((x & 0xFFFF000000000000) == 0) {
    n += 16;
    x <<= 16;
  }
  if ((x & 0xFF00000000000000) == 0) {
    n += 8;
    x <<= 8;
  }
  if ((x & 0xF000000000000000) == 0) {
    n += 4;
    x <<= 4;
  }
  if ((x & 0xC000000000000000) == 0) {
    n += 2;
    x <<= 2;
  }
  if (x >= 0) {
    n += 1;
  }
  return n;
}

const bool supportsPackedKeyCache = true;

final Uint32List _leMasks32 = Uint32List.fromList([
  0,
  0x000000FF,
  0x0000FFFF,
  0x00FFFFFF,
  0xFFFFFFFF,
]);

// 100% Smi-safe 32-bit mixing hashes (zero Mint boxing in JIT, fast on ARM64 & x64).
@pragma('vm:prefer-inline')
int _hash32a(int w0) => (((w0 ^ (w0 >>> 16)) * 0x45D9F3B) >>> 18) & 511;

@pragma('vm:prefer-inline')
int _hash32b(int w0, int w1) {
  final x = (w0 ^ (w1 * 31)) & 0x3FFFFFFF;
  return ((x * 0x1E35A7BD) >>> 21) & 511;
}

/// Fixed-size direct-mapped cache for repeated ASCII strings/keys (1..40 bytes).
/// Uses Smi-safe `Uint32` loads and `Uint32List` storage (zero Mint boxing in
/// JIT, half the L1 footprint of `Int64List`, fast on ARM64 and x64).
final class KeyCache {
  static const int _size = 512;
  static const int _longSize = 256;
  static const int _longMask = _longSize - 1;

  // 1..4 byte strings
  final List<String?> _s1 = List<String?>.filled(_size, null);
  final Uint32List _w1 = Uint32List(_size);
  final Uint8List _l1 = Uint8List(_size);

  // 5..8 byte strings
  final List<String?> _s2 = List<String?>.filled(_size, null);
  final Uint32List _w2a = Uint32List(_size);
  final Uint32List _w2b = Uint32List(_size);
  final Uint8List _l2 = Uint8List(_size);

  // 9..12 byte strings
  final List<String?> _s3 = List<String?>.filled(_size, null);
  final Uint32List _w3a = Uint32List(_size);
  final Uint32List _w3b = Uint32List(_size);
  final Uint32List _w3c = Uint32List(_size);
  final Uint8List _l3 = Uint8List(_size);

  // 13..40 byte strings (verified on hit)
  final List<String?> _sLong = List<String?>.filled(_longSize, null);
  final Uint32List _hLong = Uint32List(_longSize);

  /// Updated with the position immediately after the closing `"` when
  /// [tryScanAndLookup] returns a non-null string.
  int nextPos = 0;

  /// Fused 32-bit SWAR scan + Smi-safe cache lookup starting at [start]
  /// (the byte immediately after opening `"`).
  ///
  /// Returns the interned string and stores the next byte offset in [nextPos],
  /// or returns `null` if an escape/UTF-8/control byte or near-EOF was hit.
  @pragma('vm:prefer-inline')
  String? tryScanAndLookup(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int totalLen,
  ) {
    if (bd == null || start + 4 > totalLen) return null;

    // 1st 32-bit load: covers 0..3 byte strings in 1 load, zero loop, zero Mint.
    final r0 = bd.getUint32(start, Endian.little);
    final m0 = _stringStopMask32(r0);
    if (m0 != 0) {
      final k = _firstByteIndex32(m0);
      if (((r0 >>> (k << 3)) & 0xFF) != 0x22) return null;
      final end = start + k;
      nextPos = end + 1;
      if (k == 0) return '';
      return _lookup1(r0 & _leMasks32[k], k, bytes, start, end);
    }

    // 2nd 32-bit load: covers 4..7 byte strings in 2 loads, zero loop, zero Mint.
    if (start + 8 > totalLen) return null;
    final r1 = bd.getUint32(start + 4, Endian.little);
    final m1 = _stringStopMask32(r1);
    if (m1 != 0) {
      final k1 = _firstByteIndex32(m1);
      if (((r1 >>> (k1 << 3)) & 0xFF) != 0x22) return null;
      final end = start + 4 + k1;
      nextPos = end + 1;
      if (k1 == 0) return _lookup1(r0, 4, bytes, start, end);
      return _lookup2(r0, r1 & _leMasks32[k1], 4 + k1, bytes, start, end);
    }

    // 3rd 32-bit load: covers 8..11 byte strings (e.g. "created_at", "completed", "archived").
    if (start + 12 > totalLen) return null;
    final r2 = bd.getUint32(start + 8, Endian.little);
    final m2 = _stringStopMask32(r2);
    if (m2 != 0) {
      final k2 = _firstByteIndex32(m2);
      if (((r2 >>> (k2 << 3)) & 0xFF) != 0x22) return null;
      final end = start + 8 + k2;
      nextPos = end + 1;
      if (k2 == 0) return _lookup2(r0, r1, 8, bytes, start, end);
      return _lookup3(r0, r1, r2 & _leMasks32[k2], 8 + k2, bytes, start, end);
    }

    // Exact 12-byte check (e.g. "event_record").
    final p12 = start + 12;
    if (p12 < totalLen && bytes[p12] == 0x22) {
      nextPos = p12 + 1;
      return _lookup3(r0, r1, r2, 12, bytes, start, p12);
    }

    // Longer strings (13+ bytes): finish with SWAR scan from +12.
    final end = scanAsciiString(bytes, bd, p12, totalLen);
    if (end >= totalLen || bytes[end] != 0x22) return null;
    nextPos = end + 1;
    final keyLen = end - start;
    if (keyLen <= 40) {
      final rLast = bd.getUint32(end - 4, Endian.little);
      final h = (r0 ^ (r1 * 31) ^ (r2 * 131) ^ (rLast * 997) ^ keyLen) &
          0x3FFFFFFF;
      final slot = ((h * 0x1E35A7BD) >>> 22) & _longMask;
      final hit = _sLong[slot];
      if (hit != null && _hLong[slot] == h && hit.length == keyLen) {
        var match = true;
        for (var i = 0; i < keyLen; i++) {
          if (hit.codeUnitAt(i) != bytes[start + i]) {
            match = false;
            break;
          }
        }
        if (match) return hit;
      }
      final created = String.fromCharCodes(bytes, start, end);
      _sLong[slot] = created;
      _hLong[slot] = h;
      return created;
    }

    return String.fromCharCodes(bytes, start, end);
  }

  @pragma('vm:prefer-inline')
  String lookupOrInsert(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int end,
    int totalLen,
  ) =>
      end == start ? '' : String.fromCharCodes(bytes, start, end);

  @pragma('vm:prefer-inline')
  String _lookup1(int w0, int len, Uint8List bytes, int start, int end) {
    final slot = _hash32a(w0);
    final hit = _s1[slot];
    if (hit != null && _w1[slot] == w0 && _l1[slot] == len) {
      return hit;
    }
    final created = String.fromCharCodes(bytes, start, end);
    _s1[slot] = created;
    _w1[slot] = w0;
    _l1[slot] = len;
    return created;
  }

  @pragma('vm:prefer-inline')
  String _lookup2(
    int w0,
    int w1,
    int len,
    Uint8List bytes,
    int start,
    int end,
  ) {
    final slot = _hash32b(w0, w1);
    final hit = _s2[slot];
    if (hit != null &&
        _w2a[slot] == w0 &&
        _w2b[slot] == w1 &&
        _l2[slot] == len) {
      return hit;
    }
    final created = String.fromCharCodes(bytes, start, end);
    _s2[slot] = created;
    _w2a[slot] = w0;
    _w2b[slot] = w1;
    _l2[slot] = len;
    return created;
  }

  @pragma('vm:prefer-inline')
  String _lookup3(
    int w0,
    int w1,
    int w2,
    int len,
    Uint8List bytes,
    int start,
    int end,
  ) {
    final slot = _hash32b(w0 ^ (w2 * 131), w1);
    final hit = _s3[slot];
    if (hit != null &&
        _w3a[slot] == w0 &&
        _w3b[slot] == w1 &&
        _w3c[slot] == w2 &&
        _l3[slot] == len) {
      return hit;
    }
    final created = String.fromCharCodes(bytes, start, end);
    _s3[slot] = created;
    _w3a[slot] = w0;
    _w3b[slot] = w1;
    _w3c[slot] = w2;
    _l3[slot] = len;
    return created;
  }
}

/// Fixed-size direct-mapped cache for repeated ASCII strings decoded from [String].
/// Uses Smi-safe 28-bit/56-bit words (zero Mint boxing in JIT or ARM64 AOT).
final class StringKeyCache {
  static const int _size = 512;
  static const int _longSize = 256;
  static const int _longMask = _longSize - 1;

  final List<String?> _s1 = List<String?>.filled(_size, null);
  final List<int> _w1 = List<int>.filled(_size, 0);
  final Uint8List _l1 = Uint8List(_size);

  final List<String?> _s2 = List<String?>.filled(_size, null);
  final List<int> _w2a = List<int>.filled(_size, 0);
  final List<int> _w2b = List<int>.filled(_size, 0);
  final Uint8List _l2 = Uint8List(_size);

  final List<String?> _sLong = List<String?>.filled(_longSize, null);
  final Uint32List _hLong = Uint32List(_longSize);

  @pragma('vm:prefer-inline')
  static int _smiHash1(int w1) {
    final folded = (w1 ^ (w1 >>> 28)) & 0x3FFFFFFF;
    return ((folded * 0x1E35A7BD) >>> 21) & 511;
  }

  @pragma('vm:prefer-inline')
  static int _smiHash2(int w1, int w2) {
    final x = w1 ^ (w2 * 31);
    final folded = (x ^ (x >>> 28)) & 0x3FFFFFFF;
    return ((folded * 0x1E35A7BD) >>> 21) & 511;
  }

  @pragma('vm:prefer-inline')
  String lookupOrInsert1(int w1, int len, String src, int start, int end) {
    final slot = _smiHash1(w1);
    final hit = _s1[slot];
    if (hit != null && _w1[slot] == w1 && _l1[slot] == len) {
      return hit;
    }
    final created = src.substring(start, end);
    _s1[slot] = created;
    _w1[slot] = w1;
    _l1[slot] = len;
    return created;
  }

  @pragma('vm:prefer-inline')
  String lookupOrInsert2(
    int w1,
    int w2,
    int len,
    String src,
    int start,
    int end,
  ) {
    final slot = _smiHash2(w1, w2);
    final hit = _s2[slot];
    if (hit != null &&
        _w2a[slot] == w1 &&
        _w2b[slot] == w2 &&
        _l2[slot] == len) {
      return hit;
    }
    final created = src.substring(start, end);
    _s2[slot] = created;
    _w2a[slot] = w1;
    _w2b[slot] = w2;
    _l2[slot] = len;
    return created;
  }

  @pragma('vm:prefer-inline')
  String lookupOrInsertLong(
    int w1,
    int w2,
    int keyLen,
    String src,
    int start,
    int end,
  ) {
    final tail = ((src.codeUnitAt(end - 4) & 0x7F) << 21) |
        ((src.codeUnitAt(end - 3) & 0x7F) << 14) |
        ((src.codeUnitAt(end - 2) & 0x7F) << 7) |
        (src.codeUnitAt(end - 1) & 0x7F);
    final h = (w1 ^ (w2 * 31) ^ (tail * 131) ^ keyLen) & 0x3FFFFFFF;
    final slot = ((h * 0x1E35A7BD) >>> 22) & _longMask;
    final hit = _sLong[slot];
    if (hit != null && _hLong[slot] == h && hit.length == keyLen) {
      var match = true;
      for (var i = 0; i < keyLen; i++) {
        if (hit.codeUnitAt(i) != src.codeUnitAt(start + i)) {
          match = false;
          break;
        }
      }
      if (match) return hit;
    }
    final created = src.substring(start, end);
    _sLong[slot] = created;
    _hLong[slot] = h;
    return created;
  }
}

// --- Pure-Dart Ryu shortest-decimal double-to-ASCII encoder (VM/AOT) ---
// Covers all normal doubles with -170 <= e2 < 0 (~1e-51 .. ~4.5e15),
// where 5^i fits exactly in 128 bits (0 <= i <= 54, zero table rounding error).

const int _signBit64 = -9223372036854775808; // 0x8000000000000000
const int _ryuMaxPow5 = 54;

final _RyuPow5Table _ryuPow5 = _RyuPow5Table();

final class _RyuPow5Table {
  _RyuPow5Table() {
    var p = BigInt.one;
    final mask64 = (BigInt.one << 64) - BigInt.one;
    for (var i = 0; i <= _ryuMaxPow5; i++) {
      lo[i] = (p & mask64).toSigned(64).toInt();
      hi[i] = (p >> 64).toSigned(64).toInt();
      p *= BigInt.from(5);
    }
  }

  final Int64List hi = Int64List(_ryuMaxPow5 + 1);
  final Int64List lo = Int64List(_ryuMaxPow5 + 1);
}

@pragma('vm:prefer-inline')
bool _uLt64(int a, int b) => (a ^ _signBit64) < (b ^ _signBit64);

@pragma('vm:prefer-inline')
int _shiftRight192(int x2, int x1, int x0, int shift) {
  if (shift < 64) {
    return (x1 << (64 - shift)) | (x0 >>> shift);
  }
  final s = shift - 64;
  return s == 0 ? x1 : (x2 << (64 - s)) | (x1 >>> s);
}

/// Writes the shortest round-trip IEEE-754 decimal representation of finite
/// [value] directly into [buf] starting at [pos], returning the new cursor
/// position, or `-1` if [value] falls outside the fast Ryu range (caller falls
/// back to `value.toString()`).
///
/// Caller must guarantee at least 32 bytes of free space in [buf] at [pos].
int writeDoubleRyu(
  double value,
  Uint8List buf,
  int pos,
  ByteData floatBits,
  Uint8List digitPairs,
) {
  floatBits.setFloat64(0, value, Endian.host);
  final bits = floatBits.getInt64(0, Endian.host);
  final negative = bits < 0;
  final ieeeMantissa = bits & 0x000FFFFFFFFFFFFF;
  final ieeeExponent = (bits >>> 52) & 0x7FF;

  // Handle +/-0.0 directly.
  if (ieeeExponent == 0) {
    if (ieeeMantissa != 0) return -1; // subnormal -> fallback
    if (negative) buf[pos++] = 0x2D;
    buf[pos++] = 0x30;
    buf[pos++] = 0x2E;
    buf[pos++] = 0x30;
    return pos;
  }

  final e2 = ieeeExponent - 1075; // ieeeExponent - 1023 - 52
  if (e2 >= 0 || e2 < -170) return -1;

  final m = 0x0010000000000000 | ieeeMantissa; // 53-bit significand
  final mmShift = ieeeMantissa != 0 ? 1 : 0;

  final negE2 = -e2;
  final qRaw = ((negE2 * 732923) >>> 20) - 1;
  final q = qRaw > 0 ? qRaw : 0;
  final e10 = e2 + q;
  final i = negE2 - q;
  if (i > _ryuMaxPow5) return -1;

  final pHi = _ryuPow5.hi[i];
  final pLo = _ryuPow5.lo[i];

  // Exact 192-bit product (w2, w1, w0) = (4 * m) * 5^i.
  final u = m << 2;
  const mask32 = 0xFFFFFFFF;
  final uLo = u & mask32;
  final uHi = u >>> 32;

  final loLo = pLo & mask32;
  final loHi = pLo >>> 32;
  final a0 = uLo * loLo;
  final a1 = uLo * loHi;
  final a2 = uHi * loLo;
  final a3 = uHi * loHi;
  final mid0 = (a0 >>> 32) + (a1 & mask32) + (a2 & mask32);
  final p0Lo = (a0 & mask32) | ((mid0 & mask32) << 32);
  final p0Hi = a3 + (a1 >>> 32) + (a2 >>> 32) + (mid0 >>> 32);

  final hiLo = pHi & mask32;
  final hiHi = pHi >>> 32;
  final b0 = uLo * hiLo;
  final b1 = uLo * hiHi;
  final b2 = uHi * hiLo;
  final b3 = uHi * hiHi;
  final mid1 = (b0 >>> 32) + (b1 & mask32) + (b2 & mask32);
  final p1Lo = (b0 & mask32) | ((mid1 & mask32) << 32);
  final p1Hi = b3 + (b1 >>> 32) + (b2 >>> 32) + (mid1 >>> 32);

  final w0 = p0Lo;
  final w1 = p1Lo + p0Hi;
  final w2 = p1Hi + (_uLt64(w1, p1Lo) ? 1 : 0);

  // Derive vp = (4*m + 2) * 5^i and vm = (4*m - 1 - mmShift) * 5^i via 128-bit add/sub.
  final addLo = pLo << 1;
  final addHi = (pHi << 1) | (pLo >>> 63);
  final vp0 = w0 + addLo;
  final c0 = _uLt64(vp0, w0) ? 1 : 0;
  final vp1a = w1 + addHi;
  final vp1 = vp1a + c0;
  final c1 = (_uLt64(vp1a, w1) ? 1 : 0) + (c0 != 0 && vp1 == 0 ? 1 : 0);
  final vp2 = w2 + c1;

  final subLo = mmShift == 1 ? addLo : pLo;
  final subHi = mmShift == 1 ? addHi : pHi;
  final vm0 = w0 - subLo;
  final br0 = _uLt64(w0, subLo) ? 1 : 0;
  final vm1a = w1 - subHi;
  final br1a = _uLt64(w1, subHi) ? 1 : 0;
  final vm1 = vm1a - br0;
  final br1b = (br0 != 0 && vm1a == 0) ? 1 : 0;
  final vm2 = w2 - br1a - br1b;

  final shift = q + 2;
  var vr = _shiftRight192(w2, w1, w0, shift);
  var vp = _shiftRight192(vp2, vp1, vp0, shift);
  var vm = _shiftRight192(vm2, vm1, vm0, shift);

  var vrIsTrailingZeros = q <= 52 && (m & ((1 << q) - 1)) == 0;
  var removed = 0;
  var lastRemovedDigit = 0;

  // Fast 100-at-a-time trimming when >= 2 trailing digits can be dropped.
  while (vp >= 100) {
    final vpDiv100 = vp ~/ 100;
    final vmDiv100 = vm ~/ 100;
    if (vpDiv100 <= vmDiv100) break;
    final vrDiv100 = vr ~/ 100;
    final rem100 = vr - vrDiv100 * 100;
    if (vrIsTrailingZeros && (lastRemovedDigit != 0 || (rem100 % 10) != 0)) {
      vrIsTrailingZeros = false;
    }
    lastRemovedDigit = rem100 ~/ 10;
    vr = vrDiv100;
    vp = vpDiv100;
    vm = vmDiv100;
    removed += 2;
  }

  // Final 10-at-a-time trimming.
  while (true) {
    final vpDiv10 = vp ~/ 10;
    final vmDiv10 = vm ~/ 10;
    if (vpDiv10 <= vmDiv10) break;
    final vrDiv10 = vr ~/ 10;
    if (vrIsTrailingZeros && lastRemovedDigit != 0) {
      vrIsTrailingZeros = false;
    }
    lastRemovedDigit = vr - vrDiv10 * 10;
    vr = vrDiv10;
    vp = vpDiv10;
    vm = vmDiv10;
    removed++;
  }

  final int output;
  if (vr == vm) {
    output = vr + 1;
  } else if (vr == vp) {
    output = vr;
  } else if (lastRemovedDigit > 5 ||
      (lastRemovedDigit == 5 && (!vrIsTrailingZeros || (vr & 1) == 1))) {
    output = vr + 1;
  } else {
    output = vr;
  }

  final exp = e10 + removed;

  // Count decimal digits of output (1..17) and compute scientific exponent.
  var out = output;
  // Write digits backward into the tail of our 32-byte reserved window.
  final tailEnd = pos + 30;
  var cursor = tailEnd;
  while (out >= 100) {
    final qd = out ~/ 100;
    final r = (out - qd * 100) * 2;
    out = qd;
    buf[--cursor] = digitPairs[r + 1];
    buf[--cursor] = digitPairs[r];
  }
  if (out >= 10) {
    final r = out * 2;
    buf[--cursor] = digitPairs[r + 1];
    buf[--cursor] = digitPairs[r];
  } else {
    buf[--cursor] = 0x30 + out;
  }

  final numDigits = tailEnd - cursor;
  final sciExp = exp + numDigits - 1;

  // Match Dart's fixed-point threshold [-6, 20]; fall back to toString() for scientific notation.
  if (sciExp < -6 || sciExp >= 21) return -1;

  if (negative) buf[pos++] = 0x2D;

  final dotPos = numDigits + exp; // number of digits before decimal point
  if (dotPos <= 0) {
    // 0.000...digits
    buf[pos++] = 0x30;
    buf[pos++] = 0x2E;
    for (var z = 0; z < -dotPos; z++) {
      buf[pos++] = 0x30;
    }
    for (var k = 0; k < numDigits; k++) {
      buf[pos++] = buf[cursor + k];
    }
  } else if (dotPos < numDigits) {
    // digits[0..dotPos].digits[dotPos..numDigits]
    for (var k = 0; k < dotPos; k++) {
      buf[pos++] = buf[cursor + k];
    }
    buf[pos++] = 0x2E;
    for (var k = dotPos; k < numDigits; k++) {
      buf[pos++] = buf[cursor + k];
    }
  } else {
    // Integer-valued double: digits + trailing zeros + ".0"
    for (var k = 0; k < numDigits; k++) {
      buf[pos++] = buf[cursor + k];
    }
    for (var z = 0; z < dotPos - numDigits; z++) {
      buf[pos++] = 0x30;
    }
    buf[pos++] = 0x2E;
    buf[pos++] = 0x30;
  }
  return pos;
}
