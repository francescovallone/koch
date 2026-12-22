import 'dart:typed_data';

final Uint32List _leMasks32 = Uint32List.fromList([
  0,
  0x000000FF,
  0x0000FFFF,
  0x00FFFFFF,
  0xFFFFFFFF,
]);

/// Precompiled set of JSON object keys for zero-`String`-allocation integer
/// dispatch in `KochReader.nextKeyId`.
///
/// Construct once (for example as a `static final`) and pass to
/// `KochReader.nextKeyId` to switch on dense integer key IDs instead of
/// interning and comparing `String` objects:
///
/// ```dart
/// final keys = KochKeySet(['id', 'name', 'score']);
/// reader.beginObject();
/// for (int id; (id = reader.nextKeyId(keys)) != KochKeySet.end;) {
///   switch (id) {
///     case 0:
///       userId = reader.readInt();
///     case 1:
///       name = reader.readString();
///     case 2:
///       score = reader.readDouble();
///     default:
///       reader.skipValue();
///   }
/// }
/// ```
final class KochKeySet {
  /// Sentinel returned by `KochReader.nextKeyId` when the closing `}` of the
  /// current object has been consumed.
  static const int end = -1;

  /// Sentinel returned by `KochReader.nextKeyId` when a valid JSON property
  /// name is not present in this key set.
  static const int unknown = -2;

  /// Creates a key set mapping each unique key in [keys] to its 0-based index.
  ///
  /// Throws an [ArgumentError] if [keys] contains duplicate entries.
  KochKeySet(List<String> keys)
      : length = keys.length,
        _names = List<String>.unmodifiable(keys),
        _byName = <String, int>{} {
    var tableSize = 16;
    while (tableSize < keys.length * 4) {
      tableSize <<= 1;
    }
    _mask = tableSize - 1;
    _ids = Int32List(tableSize)..fillRange(0, tableSize, unknown);
    _w0 = Uint32List(tableSize);
    _w1 = Uint32List(tableSize);
    _w2 = Uint32List(tableSize);
    _keyLen = Uint16List(tableSize);
    _longOff = Uint32List(tableSize);

    final longBuilder = BytesBuilder(copy: false);
    for (var i = 0; i < keys.length; i++) {
      final key = keys[i];
      if (_byName.containsKey(key)) {
        throw ArgumentError.value(key, 'keys', 'Duplicate key in KochKeySet');
      }
      _byName[key] = i;

      if (key.isEmpty) {
        _emptyId = i;
        continue;
      }

      // Only plain unescaped ASCII keys enter the fast Uint32 byte table;
      // non-ASCII UTF-8 keys still match via `_byName` on the slow path.
      var isPlainAscii = true;
      for (var j = 0; j < key.length; j++) {
        final c = key.codeUnitAt(j);
        if (c < 0x20 || c >= 0x80 || c == 0x22 || c == 0x5C) {
          isPlainAscii = false;
          break;
        }
      }
      if (!isPlainAscii) continue;

      final kLen = key.length;
      if (kLen <= 12) {
        final w0 = _packWordFromString(key, 0);
        final w1 = kLen > 4 ? _packWordFromString(key, 4) : 0;
        final w2 = kLen > 8 ? _packWordFromString(key, 8) : 0;
        var slot = _hashWords(w0, w1, w2, kLen) & _mask;
        while (_ids[slot] != unknown) {
          slot = (slot + 1) & _mask;
        }
        _ids[slot] = i;
        _w0[slot] = w0;
        _w1[slot] = w1;
        _w2[slot] = w2;
        _keyLen[slot] = kLen;
      } else {
        final w0 = _packWordFromString(key, 0);
        final w1 = _packWordFromString(key, 4);
        final wLast = _packWordFromString(key, kLen - 4);
        var slot = _hashWords(w0, w1, wLast, kLen) & _mask;
        while (_ids[slot] != unknown) {
          slot = (slot + 1) & _mask;
        }
        _ids[slot] = i;
        _w0[slot] = w0;
        _w1[slot] = w1;
        _w2[slot] = wLast;
        _keyLen[slot] = kLen;
        _longOff[slot] = longBuilder.length;
        for (var j = 0; j < kLen; j++) {
          longBuilder.addByte(key.codeUnitAt(j));
        }
      }
    }
    _longBytes = longBuilder.takeBytes();
  }

  /// Number of keys in this set.
  final int length;

  final List<String> _names;
  final Map<String, int> _byName;
  late final int _mask;
  late final Int32List _ids;
  late final Uint32List _w0;
  late final Uint32List _w1;
  late final Uint32List _w2;
  late final Uint16List _keyLen;
  late final Uint32List _longOff;
  late final Uint8List _longBytes;
  int _emptyId = unknown;

  /// Returns the key name registered at [index].
  String operator [](int index) => _names[index];

  /// Unmodifiable view of the registered key names in index order.
  List<String> get names => _names;

  /// Looks up a decoded [String] key (used on the slow path when a key contains
  /// escape sequences or multi-byte UTF-8 characters).
  @pragma('vm:prefer-inline')
  int lookupString(String key) => _byName[key] ?? unknown;

  /// Matches an unescaped ASCII slice `bytes[start..end)` directly against the
  /// precompiled table without allocating a [String].
  @pragma('vm:prefer-inline')
  int matchAscii(
    Uint8List bytes,
    ByteData? bd,
    int start,
    int end,
    int totalLen,
  ) {
    final kLen = end - start;
    if (kLen == 0) return _emptyId;

    final int w0;
    final int w1;
    final int w2;
    if (kLen <= 12) {
      if (bd != null && start + 4 <= totalLen) {
        if (kLen <= 4) {
          w0 = bd.getUint32(start, Endian.little) & _leMasks32[kLen];
          w1 = 0;
          w2 = 0;
        } else if (kLen <= 8 && start + 8 <= totalLen) {
          w0 = bd.getUint32(start, Endian.little);
          w1 = bd.getUint32(start + 4, Endian.little) & _leMasks32[kLen - 4];
          w2 = 0;
        } else if (start + 12 <= totalLen) {
          w0 = bd.getUint32(start, Endian.little);
          w1 = bd.getUint32(start + 4, Endian.little);
          w2 = bd.getUint32(start + 8, Endian.little) & _leMasks32[kLen - 8];
        } else {
          w0 = _packWordFromBytes(bytes, start, end);
          w1 = kLen > 4 ? _packWordFromBytes(bytes, start + 4, end) : 0;
          w2 = kLen > 8 ? _packWordFromBytes(bytes, start + 8, end) : 0;
        }
      } else {
        w0 = _packWordFromBytes(bytes, start, end);
        w1 = kLen > 4 ? _packWordFromBytes(bytes, start + 4, end) : 0;
        w2 = kLen > 8 ? _packWordFromBytes(bytes, start + 8, end) : 0;
      }

      var slot = _hashWords(w0, w1, w2, kLen) & _mask;
      while (true) {
        final id = _ids[slot];
        if (id == unknown) return unknown;
        if (_keyLen[slot] == kLen &&
            _w0[slot] == w0 &&
            _w1[slot] == w1 &&
            _w2[slot] == w2) {
          return id;
        }
        slot = (slot + 1) & _mask;
      }
    }

    // Keys longer than 12 bytes: hash first 8 + last 4 bytes, verify bytes on hit.
    if (bd != null) {
      w0 = bd.getUint32(start, Endian.little);
      w1 = bd.getUint32(start + 4, Endian.little);
      w2 = bd.getUint32(end - 4, Endian.little);
    } else {
      w0 = _packWordFromBytes(bytes, start, end);
      w1 = _packWordFromBytes(bytes, start + 4, end);
      w2 = _packWordFromBytes(bytes, end - 4, end);
    }

    var slot = _hashWords(w0, w1, w2, kLen) & _mask;
    while (true) {
      final id = _ids[slot];
      if (id == unknown) return unknown;
      if (_keyLen[slot] == kLen &&
          _w0[slot] == w0 &&
          _w1[slot] == w1 &&
          _w2[slot] == w2) {
        final off = _longOff[slot];
        final lb = _longBytes;
        var match = true;
        for (var i = 8; i < kLen - 4; i++) {
          if (lb[off + i] != bytes[start + i]) {
            match = false;
            break;
          }
        }
        if (match) return id;
      }
      slot = (slot + 1) & _mask;
    }
  }

  @pragma('vm:prefer-inline')
  static int _hashWords(int w0, int w1, int w2, int len) {
    final x = (w0 ^ (w1 * 31) ^ (w2 * 131) ^ len) & 0x3FFFFFFF;
    return (x * 0x1E35A7BD) >>> 21;
  }

  static int _packWordFromString(String s, int offset) {
    final len = s.length;
    var w = 0;
    if (offset < len) w |= s.codeUnitAt(offset);
    if (offset + 1 < len) w |= s.codeUnitAt(offset + 1) << 8;
    if (offset + 2 < len) w |= s.codeUnitAt(offset + 2) << 16;
    if (offset + 3 < len) w |= s.codeUnitAt(offset + 3) << 24;
    return w;
  }

  @pragma('vm:prefer-inline')
  static int _packWordFromBytes(Uint8List b, int offset, int end) {
    var w = 0;
    if (offset < end) w |= b[offset];
    if (offset + 1 < end) w |= b[offset + 1] << 8;
    if (offset + 2 < end) w |= b[offset + 2] << 16;
    if (offset + 3 < end) w |= b[offset + 3] << 24;
    return w;
  }
}
