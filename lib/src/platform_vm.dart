import 'dart:typed_data';

import 'tables.dart';

const int _minPow5 = -27;
const int _maxPow5 = 27;
const int _pow5Count = _maxPow5 - _minPow5 + 1;

const int _hiBits = -9187201950435737472; // 0x8080808080808080
const int _loBits = 0x7F7F7F7F7F7F7F7F;
const int _ones = 0x0101010101010101;
const int _spaces = 0x2020202020202020;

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

/// Borrow-free SWAR test: bit 7 is 1 in each byte of [w] not equal to [rep].
@pragma('vm:prefer-inline')
int _neqByte(int w, int rep) {
  final x = w ^ rep;
  return ((x & _loBits) + _loBits) | x;
}

/// Scans forward through unescaped ASCII bytes (`0x20..0x7F` excluding `"` and `\`)
/// 8 bytes at a time, jumping directly to the exact stopping byte via SWAR ctz.
@pragma('vm:prefer-inline')
int scanAsciiString(Uint8List bytes, ByteData? bd, int pos, int len) {
  if (bd != null) {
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

/// Skips JSON whitespace (`0x20`, `0x0A`, `0x0D`, `0x09`) 8 bytes at a time
/// using borrow-free SWAR and jumps directly to the first non-whitespace byte.
@pragma('vm:prefer-inline')
int skipWhitespaceFast(Uint8List bytes, ByteData? bd, int pos, int len) {
  if (bd != null) {
    final end8 = len - 8;
    while (pos <= end8) {
      final w = bd.getUint64(pos, Endian.little);
      if (w == _spaces) {
        pos += 8;
        continue;
      }
      final nonWs = _neqByte(w, _spaces) &
          _neqByte(w, 0x0A0A0A0A0A0A0A0A) &
          _neqByte(w, 0x0D0D0D0D0D0D0D0D) &
          _neqByte(w, 0x0909090909090909) &
          _hiBits;
      if (nonWs != 0) return pos + _firstByteIndex(nonWs);
      pos += 8;
    }
  }
  while (pos < len) {
    final b = bytes[pos];
    if (b != 0x20 && b != 0x0A && b != 0x0D && b != 0x09) break;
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

final Int64List _leMasks = Int64List.fromList([
  0,
  0x00000000000000FF,
  0x000000000000FFFF,
  0x0000000000FFFFFF,
  0x00000000FFFFFFFF,
  0x000000FFFFFFFFFF,
  0x0000FFFFFFFFFFFF,
  0x00FFFFFFFFFFFFFF,
  -1,
]);

/// Fixed-size direct-mapped cache for repeated ASCII object keys (1..40 bytes).
/// Fuses SWAR quote scanning with 1-load / 2-load 64-bit word extraction for
/// 1..15 byte keys (zero loop, zero extra reads).
final class KeyCache {
  static const int _size = 512;
  static const int _mask = _size - 1;
  static const int _longSize = 256;
  static const int _longMask = _longSize - 1;
  static const int _hashMul = -7046029254386353131; // 0x9E3779B97F4A7C15

  final List<String?> _s1 = List<String?>.filled(_size, null);
  final Int64List _w1 = Int64List(_size);
  final Uint8List _l1 = Uint8List(_size);

  final List<String?> _s2 = List<String?>.filled(_size, null);
  final Int64List _w2a = Int64List(_size);
  final Int64List _w2b = Int64List(_size);
  final Uint8List _l2 = Uint8List(_size);

  final List<String?> _sLong = List<String?>.filled(_longSize, null);
  final Int64List _hLong = Int64List(_longSize);

  /// Updated with the position immediately after the closing `"` when
  /// [tryScanAndLookup] returns a non-null key.
  int nextPos = 0;

  /// Fused 1-load / 2-load fast path for unescaped ASCII object keys starting at
  /// [start] (the byte immediately after opening `"`).
  ///
  /// Returns the interned key and stores the next byte offset in [nextPos], or
  /// returns `null` if an escape/UTF-8/control byte or near-EOF was hit.
  @pragma('vm:prefer-inline')
  String? tryScanAndLookup(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int totalLen,
  ) {
    if (bd == null || start + 8 > totalLen) return null;

    // 1st 64-bit load covers 0..7 byte keys in a single load with zero loop.
    final w1Raw = bd.getUint64(start, Endian.little);
    final m1 = _stringStopMask(w1Raw);
    if (m1 != 0) {
      final k = _firstByteIndex(m1);
      if (((w1Raw >>> (k << 3)) & 0xFF) != 0x22) return null;
      final end = start + k;
      nextPos = end + 1;
      if (k == 0) return '';
      final w1 = w1Raw & _leMasks[k];
      return _lookup1(w1, k, bytes, start, end);
    }

    // 2nd 64-bit load covers 8..15 byte keys with zero loop.
    if (start + 16 > totalLen) return null;
    final w2Raw = bd.getUint64(start + 8, Endian.little);
    final m2 = _stringStopMask(w2Raw);
    if (m2 != 0) {
      final k2 = _firstByteIndex(m2);
      if (((w2Raw >>> (k2 << 3)) & 0xFF) != 0x22) return null;
      final end = start + 8 + k2;
      nextPos = end + 1;
      if (k2 == 0) {
        return _lookup1(w1Raw, 8, bytes, start, end);
      }
      final w2 = w2Raw & _leMasks[k2];
      return _lookup2(w1Raw, w2, 8 + k2, bytes, start, end);
    }

    // Exact 16-byte key check before continuing SWAR scan.
    final p16 = start + 16;
    if (p16 < totalLen && bytes[p16] == 0x22) {
      nextPos = p16 + 1;
      return _lookup2(w1Raw, w2Raw, 16, bytes, start, p16);
    }

    // Longer keys (17+ bytes): continue SWAR scan from +16.
    final end = scanAsciiString(bytes, bd, p16, totalLen);
    if (end >= totalLen || bytes[end] != 0x22) return null;
    nextPos = end + 1;
    final keyLen = end - start;
    if (keyLen <= 40) {
      final wLast = bd.getUint64(end - 8, Endian.little);
      final h = (w1Raw ^
              (w2Raw * _hashMul) ^
              (wLast * 0x517CC1B727220A95) ^
              keyLen) *
          _hashMul;
      final slot = (h >>> 56) & _longMask;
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
  ) {
    final keyLen = end - start;
    if (keyLen == 0) return '';
    if (keyLen <= 8) {
      var w1 = 0;
      for (var i = end - 1; i >= start; i--) {
        w1 = (w1 << 8) | bytes[i];
      }
      return _lookup1(w1, keyLen, bytes, start, end);
    }
    return String.fromCharCodes(bytes, start, end);
  }

  @pragma('vm:prefer-inline')
  String _lookup1(int w1, int len, Uint8List bytes, int start, int end) {
    final slot = ((w1 * _hashMul) >>> 55) & _mask;
    final hit = _s1[slot];
    if (hit != null && _w1[slot] == w1 && _l1[slot] == len) {
      return hit;
    }
    final created = String.fromCharCodes(bytes, start, end);
    _s1[slot] = created;
    _w1[slot] = w1;
    _l1[slot] = len;
    return created;
  }

  @pragma('vm:prefer-inline')
  String _lookup2(
    int w1,
    int w2,
    int len,
    Uint8List bytes,
    int start,
    int end,
  ) {
    final slot = (((w1 ^ (w2 * _hashMul)) * _hashMul) >>> 55) & _mask;
    final hit = _s2[slot];
    if (hit != null &&
        _w2a[slot] == w1 &&
        _w2b[slot] == w2 &&
        _l2[slot] == len) {
      return hit;
    }
    final created = String.fromCharCodes(bytes, start, end);
    _s2[slot] = created;
    _w2a[slot] = w1;
    _w2b[slot] = w2;
    _l2[slot] = len;
    return created;
  }
}

/// Fixed-size direct-mapped cache for repeated ASCII object keys decoded from [String].
final class StringKeyCache {
  static const int _size = 512;
  static const int _mask = _size - 1;
  static const int _longSize = 256;
  static const int _longMask = _longSize - 1;
  static const int _hashMul = -7046029254386353131; // 0x9E3779B97F4A7C15

  final List<String?> _s1 = List<String?>.filled(_size, null);
  final Int64List _w1 = Int64List(_size);
  final Uint8List _l1 = Uint8List(_size);

  final List<String?> _s2 = List<String?>.filled(_size, null);
  final Int64List _w2a = Int64List(_size);
  final Int64List _w2b = Int64List(_size);
  final Uint8List _l2 = Uint8List(_size);

  final List<String?> _sLong = List<String?>.filled(_longSize, null);
  final Int64List _hLong = Int64List(_longSize);

  @pragma('vm:prefer-inline')
  String lookupOrInsert1(int w1, int len, String src, int start, int end) {
    final slot = ((w1 * _hashMul) >>> 55) & _mask;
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
    final slot = (((w1 ^ (w2 * _hashMul)) * _hashMul) >>> 55) & _mask;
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
    final tail = (src.codeUnitAt(end - 4) << 24) |
        (src.codeUnitAt(end - 3) << 16) |
        (src.codeUnitAt(end - 2) << 8) |
        src.codeUnitAt(end - 1);
    final h = (w1 ^
            (w2 * _hashMul) ^
            (tail * 0x517CC1B727220A95) ^
            keyLen) *
        _hashMul;
    final slot = (h >>> 56) & _longMask;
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
