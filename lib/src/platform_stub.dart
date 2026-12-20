import 'dart:typed_data';

import 'tables.dart';

/// Byte-at-a-time fallback for JS web where 64-bit [ByteData.getUint64] is unavailable.
@pragma('vm:prefer-inline')
int scanAsciiString(Uint8List bytes, ByteData? bd, int pos, int len) {
  final lut = stringStopLut;
  while (pos < len && lut[bytes[pos]] == 0) {
    pos++;
  }
  return pos;
}

/// Byte-at-a-time fallback for JS web where 64-bit [ByteData.getUint64] is unavailable.
@pragma('vm:prefer-inline')
int skipWhitespaceFast(Uint8List bytes, ByteData? bd, int pos, int len) {
  while (pos < len) {
    final b = bytes[pos];
    if (b != 0x20 && b != 0x0A && b != 0x0D && b != 0x09) break;
    pos++;
  }
  return pos;
}

/// Eisel-Lemire 64-bit integer path is VM/AOT only; web falls back to double.parse.
double? parseFloatEiselLemire(
  int mantissa,
  int exp10,
  bool negative,
  ByteData floatBits,
) =>
    null;

/// No-op key cache on JS web (where 64-bit packed ints are unavailable).
final class KeyCache {
  int nextPos = 0;

  /// No-op key cache on JS web: caller uses `String.fromCharCodes()`.
  @pragma('vm:prefer-inline')
  String? tryScanAndLookup(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int totalLen,
  ) =>
      null;

  /// No-op key cache on JS web: caller uses `String.fromCharCodes()`.
  @pragma('vm:prefer-inline')
  String lookupOrInsert(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int end,
    int totalLen,
  ) =>
      end == start ? '' : String.fromCharCodes(bytes, start, end);
}

/// No-op string key cache on JS web.
final class StringKeyCache {
  @pragma('vm:prefer-inline')
  String lookupOrInsert1(int w1, int len, String src, int start, int end) =>
      src.substring(start, end);

  /// No-op string key cache on JS web.
  @pragma('vm:prefer-inline')
  String lookupOrInsert2(
    int w1,
    int w2,
    int len,
    String src,
    int start,
    int end,
  ) =>
      src.substring(start, end);

  /// No-op string key cache on JS web.
  @pragma('vm:prefer-inline')
  String lookupOrInsertLong(
    int w1,
    int w2,
    int keyLen,
    String src,
    int start,
    int end,
  ) =>
      src.substring(start, end);
}

/// No-op packed key cache on JS web (where 64-bit packed ints are unavailable).
const bool supportsPackedKeyCache = false;

/// Fallback on JS web: caller uses `value.toString()`.
@pragma('vm:prefer-inline')
int writeDoubleRyu(
  double value,
  Uint8List buf,
  int pos,
  ByteData floatBits,
  Uint8List digitPairs,
) =>
    -1;
