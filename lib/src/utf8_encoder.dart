import 'dart:convert';
import 'dart:typed_data';

import 'platform_stub.dart' if (dart.library.io) 'platform_vm.dart';
import 'tables.dart';

// 0 = plain ASCII (0x20..0x7F except '"' and '\')
// non-zero = needs escaping or UTF-8 multi-byte encoding
final Uint8List _encodeAsciiLut = asciiStringStopLut;

const List<int> _hexDigits = [
  0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x36, 0x37,
  0x38, 0x39, 0x61, 0x62, 0x63, 0x64, 0x65, 0x66,
];

final Uint8List _digitPairs = _buildDigitPairs();

Uint8List _buildDigitPairs() {
  final t = Uint8List(200);
  for (var i = 0; i < 100; i++) {
    t[i * 2] = 0x30 + (i ~/ 10);
    t[i * 2 + 1] = 0x30 + (i % 10);
  }
  return t;
}

/// Fast pure-Dart JSON-to-UTF-8 encoder directly interchangeable with
/// `json.encoder.fuse(utf8.encoder)` and [JsonUtf8Encoder].
///
/// Implements `Converter<Object?, List<int>>` (including chunked/stream support)
/// and returns a standalone [Uint8List] from [convert].
///
/// Reuse a single instance across sequential calls to avoid reallocating its
/// internal output buffer. Do not invoke the same instance re-entrantly (for
/// example from inside a `toJson()` or [toEncodable] callback).
final class KochEncoder extends Converter<Object?, List<int>> {
  /// Creates a UTF-8 JSON encoder.
  ///
  /// When an object is not directly JSON-encodable (`null`, `bool`, `int`,
  /// `double`, `String`, `List`, or `Map<String, Object?>`), [toEncodable] is
  /// called if provided; otherwise `object.toJson()` is invoked.
  KochEncoder({this.toEncodable}) {
    _writeMapEntryFn = _writeMapEntry;
  }

  /// Optional fallback converter for objects that are not directly JSON-encodable.
  final Object? Function(Object? nonEncodable)? toEncodable;

  Uint8List _buf = Uint8List(4096);
  int _pos = 0;
  final List<Object> _seen = <Object>[];
  final ByteData _floatBits = ByteData(8);

  late final void Function(Object?, Object?) _writeMapEntryFn;
  bool _mapFirst = true;
  Object? _currentMap;

  /// Encodes [input] directly into compact UTF-8 JSON bytes.
  ///
  /// Always returns a freshly allocated standalone [Uint8List] that is safe to
  /// retain across subsequent calls on the same [KochEncoder].
  ///
  /// Throws [JsonCyclicError] if [input] contains a cycle and
  /// [JsonUnsupportedObjectError] if it contains non-finite doubles, non-`String`
  /// map keys, or unencodable objects.
  @override
  Uint8List convert(Object? input) {
    _pos = 0;
    _seen.clear();
    try {
      _writeObject(input);
      final len = _pos;
      final out = Uint8List(len);
      out.setRange(0, len, _buf);
      return out;
    } finally {
      _seen.clear();
      _currentMap = null;
      // Release oversized scratch buffers after huge multi-MB encodes.
      if (_buf.length > 262144) {
        _buf = Uint8List(65536);
      }
    }
  }

  /// Starts a chunked conversion that encodes each added Dart object into a
  /// UTF-8 [Uint8List] and forwards it to [sink].
  @override
  Sink<Object?> startChunkedConversion(Sink<List<int>> sink) =>
      _KochEncoderSink(this, sink);

  @pragma('vm:prefer-inline')
  void _ensure(int extra) {
    final needed = _pos + extra;
    if (needed <= _buf.length) return;
    _grow(needed);
  }

  void _grow(int needed) {
    var cap = _buf.length;
    while (cap < needed) {
      cap <<= 1;
    }
    final next = Uint8List(cap);
    next.setRange(0, _pos, _buf);
    _buf = next;
  }

  void _writeObject(Object? object) {
    if (object == null) {
      _ensure(4);
      final b = _buf;
      var p = _pos;
      b[p] = 0x6E; // n
      b[p + 1] = 0x75; // u
      b[p + 2] = 0x6C; // l
      b[p + 3] = 0x6C; // l
      _pos = p + 4;
      return;
    }
    if (object is String) {
      _writeString(object);
      return;
    }
    if (object is int) {
      _writeInt(object);
      return;
    }
    if (object is double) {
      _writeDouble(object);
      return;
    }
    if (object is bool) {
      if (object) {
        _ensure(4);
        final b = _buf;
        final p = _pos;
        b[p] = 0x74; // t
        b[p + 1] = 0x72; // r
        b[p + 2] = 0x75; // u
        b[p + 3] = 0x65; // e
        _pos = p + 4;
      } else {
        _ensure(5);
        final b = _buf;
        final p = _pos;
        b[p] = 0x66; // f
        b[p + 1] = 0x61; // a
        b[p + 2] = 0x6C; // l
        b[p + 3] = 0x73; // s
        b[p + 4] = 0x65; // e
        _pos = p + 5;
      }
      return;
    }
    if (object is List) {
      _writeList(object);
      return;
    }
    if (object is Map) {
      _writeMap(object);
      return;
    }
    _writeCustom(object);
  }

  @pragma('vm:prefer-inline')
  void _checkCycle(Object object) {
    final seen = _seen;
    final n = seen.length;
    for (var i = 0; i < n; i++) {
      if (identical(object, seen[i])) {
        throw JsonCyclicError(object);
      }
    }
    seen.add(object);
  }

  void _writeCustom(Object object) {
    _checkCycle(object);
    Object? converted;
    try {
      final fn = toEncodable;
      converted = fn != null ? fn(object) : (object as dynamic).toJson();
    } catch (e) {
      throw JsonUnsupportedObjectError(object, cause: e);
    }
    _writeObject(converted);
    _seen.removeLast();
  }

  void _writeList(List<Object?> list) {
    _checkCycle(list);
    _ensure(2);
    _buf[_pos++] = 0x5B; // '['
    final len = list.length;
    if (len > 0) {
      _writeObject(list[0]);
      for (var i = 1; i < len; i++) {
        _ensure(1);
        _buf[_pos++] = 0x2C; // ','
        _writeObject(list[i]);
      }
    }
    _ensure(1);
    _buf[_pos++] = 0x5D; // ']'
    _seen.removeLast();
  }

  void _writeMap(Map<Object?, Object?> map) {
    _checkCycle(map);
    _ensure(2);
    _buf[_pos++] = 0x7B; // '{'
    if (map.isNotEmpty) {
      final prevFirst = _mapFirst;
      final prevMap = _currentMap;
      _mapFirst = true;
      _currentMap = map;
      map.forEach(_writeMapEntryFn);
      _mapFirst = prevFirst;
      _currentMap = prevMap;
    }
    _ensure(1);
    _buf[_pos++] = 0x7D; // '}'
    _seen.removeLast();
  }

  void _writeMapEntry(Object? key, Object? value) {
    if (key is! String) {
      throw JsonUnsupportedObjectError(
        _currentMap,
        cause: FormatException('Map key is not a String: $key'),
      );
    }
    if (!_mapFirst) {
      _ensure(1);
      _buf[_pos++] = 0x2C; // ','
    } else {
      _mapFirst = false;
    }
    _writeStringWithColon(key);
    _writeObject(value);
  }

  void _writeInt(int value) {
    if (identical(0, 0.0) &&
        (value > 9007199254740991 || value < -9007199254740991)) {
      _writeAsciiRaw(value.toString());
      return;
    }
    _ensure(21);
    final b = _buf;
    var p = _pos;
    if (value == 0) {
      b[p] = 0x30;
      _pos = p + 1;
      return;
    }
    if (value < 0) {
      final negated = -value;
      if (negated < 0) {
        _writeAsciiRaw('-9223372036854775808');
        return;
      }
      b[p++] = 0x2D; // '-'
      value = negated;
    }
    if (value < 10) {
      b[p] = 0x30 + value;
      _pos = p + 1;
      return;
    }
    if (value < 100) {
      final pair = value * 2;
      b[p] = _digitPairs[pair];
      b[p + 1] = _digitPairs[pair + 1];
      _pos = p + 2;
      return;
    }

    final end = p + 20;
    var cursor = end;
    var v = value;
    while (v >= 100) {
      final q = v ~/ 100;
      final r = (v - q * 100) * 2;
      v = q;
      b[--cursor] = _digitPairs[r + 1];
      b[--cursor] = _digitPairs[r];
    }
    if (v >= 10) {
      final r = v * 2;
      b[--cursor] = _digitPairs[r + 1];
      b[--cursor] = _digitPairs[r];
    } else {
      b[--cursor] = 0x30 + v;
    }
    final count = end - cursor;
    for (var i = 0; i < count; i++) {
      b[p + i] = b[cursor + i];
    }
    _pos = p + count;
  }

  @pragma('vm:prefer-inline')
  void _writeDouble(double value) {
    if (!value.isFinite) {
      throw JsonUnsupportedObjectError(value);
    }
    _ensure(32);
    final nextPos = writeDoubleRyu(value, _buf, _pos, _floatBits, _digitPairs);
    if (nextPos >= 0) {
      _pos = nextPos;
      return;
    }
    _writeAsciiRaw(value.toString());
  }

  @pragma('vm:prefer-inline')
  void _writeAsciiRaw(String s) {
    final len = s.length;
    _ensure(len);
    final b = _buf;
    var p = _pos;
    for (var i = 0; i < len; i++) {
      b[p++] = s.codeUnitAt(i);
    }
    _pos = p;
  }

  /// Writes `"key":` in one reservation (avoids separate `_ensure(1)` for `:`).
  void _writeStringWithColon(String s) {
    final len = s.length;
    _ensure(len + 3);
    final b = _buf;
    final lut = _encodeAsciiLut;
    var p = _pos;
    b[p++] = 0x22; // '"'

    var i = 0;
    final end4 = len - 4;
    while (i <= end4) {
      final c0 = s.codeUnitAt(i);
      final c1 = s.codeUnitAt(i + 1);
      final c2 = s.codeUnitAt(i + 2);
      final c3 = s.codeUnitAt(i + 3);
      if ((c0 | c1 | c2 | c3) < 128 &&
          (lut[c0] | lut[c1] | lut[c2] | lut[c3]) == 0) {
        b[p] = c0;
        b[p + 1] = c1;
        b[p + 2] = c2;
        b[p + 3] = c3;
        p += 4;
        i += 4;
        continue;
      }
      break;
    }
    while (i < len) {
      final c = s.codeUnitAt(i);
      if (c < 128 && lut[c] == 0) {
        b[p++] = c;
        i++;
        continue;
      }
      _pos = p;
      _writeStringSlow(s, i);
      _ensure(1);
      _buf[_pos++] = 0x3A; // ':'
      return;
    }

    b[p] = 0x22; // '"'
    b[p + 1] = 0x3A; // ':'
    _pos = p + 2;
  }

  void _writeString(String s) {
    final len = s.length;
    _ensure(len + 2);
    final b = _buf;
    final lut = _encodeAsciiLut;
    var p = _pos;
    b[p++] = 0x22; // '"'

    var i = 0;
    final end4 = len - 4;
    while (i <= end4) {
      final c0 = s.codeUnitAt(i);
      final c1 = s.codeUnitAt(i + 1);
      final c2 = s.codeUnitAt(i + 2);
      final c3 = s.codeUnitAt(i + 3);
      if ((c0 | c1 | c2 | c3) < 128 &&
          (lut[c0] | lut[c1] | lut[c2] | lut[c3]) == 0) {
        b[p] = c0;
        b[p + 1] = c1;
        b[p + 2] = c2;
        b[p + 3] = c3;
        p += 4;
        i += 4;
        continue;
      }
      break;
    }
    while (i < len) {
      final c = s.codeUnitAt(i);
      if (c < 128 && lut[c] == 0) {
        b[p++] = c;
        i++;
        continue;
      }
      _pos = p;
      _writeStringSlow(s, i);
      return;
    }

    b[p++] = 0x22; // '"'
    _pos = p;
  }

  void _writeStringSlow(String s, int i) {
    final len = s.length;
    final lut = _encodeAsciiLut;

    while (i < len) {
      _ensure((len - i) * 3 + 8);
      final b = _buf;
      var p = _pos;
      while (i < len && p + 6 < b.length) {
        final c = s.codeUnitAt(i);
        if (c < 128) {
          if (lut[c] == 0) {
            b[p++] = c;
            i++;
            continue;
          }
          b[p++] = 0x5C; // '\'
          switch (c) {
            case 0x22:
              b[p++] = 0x22;
            case 0x5C:
              b[p++] = 0x5C;
            case 0x08:
              b[p++] = 0x62;
            case 0x0C:
              b[p++] = 0x66;
            case 0x0A:
              b[p++] = 0x6E;
            case 0x0D:
              b[p++] = 0x72;
            case 0x09:
              b[p++] = 0x74;
            default:
              b[p++] = 0x75;
              b[p++] = 0x30;
              b[p++] = 0x30;
              b[p++] = _hexDigits[c >> 4];
              b[p++] = _hexDigits[c & 0x0F];
          }
          i++;
        } else if (c < 0x800) {
          b[p++] = 0xC0 | (c >> 6);
          b[p++] = 0x80 | (c & 0x3F);
          i++;
        } else if (c >= 0xD800 && c <= 0xDBFF) {
          if (i + 1 < len) {
            final lo = s.codeUnitAt(i + 1);
            if (lo >= 0xDC00 && lo <= 0xDFFF) {
              final cp = 0x10000 + ((c - 0xD800) << 10) + (lo - 0xDC00);
              b[p++] = 0xF0 | (cp >> 18);
              b[p++] = 0x80 | ((cp >> 12) & 0x3F);
              b[p++] = 0x80 | ((cp >> 6) & 0x3F);
              b[p++] = 0x80 | (cp & 0x3F);
              i += 2;
              continue;
            }
          }
          b[p++] = 0x5C;
          b[p++] = 0x75;
          b[p++] = _hexDigits[(c >> 12) & 0xF];
          b[p++] = _hexDigits[(c >> 8) & 0xF];
          b[p++] = _hexDigits[(c >> 4) & 0xF];
          b[p++] = _hexDigits[c & 0xF];
          i++;
        } else if (c >= 0xDC00 && c <= 0xDFFF) {
          b[p++] = 0x5C;
          b[p++] = 0x75;
          b[p++] = _hexDigits[(c >> 12) & 0xF];
          b[p++] = _hexDigits[(c >> 8) & 0xF];
          b[p++] = _hexDigits[(c >> 4) & 0xF];
          b[p++] = _hexDigits[c & 0xF];
          i++;
        } else {
          b[p++] = 0xE0 | (c >> 12);
          b[p++] = 0x80 | ((c >> 6) & 0x3F);
          b[p++] = 0x80 | (c & 0x3F);
          i++;
        }
      }
      _pos = p;
    }

    _ensure(1);
    _buf[_pos++] = 0x22; // '"'
  }
}

final class _KochEncoderSink implements Sink<Object?> {
  _KochEncoderSink(this._encoder, this._out);

  final KochEncoder _encoder;
  final Sink<List<int>> _out;

  @override
  void add(Object? data) {
    _out.add(_encoder.convert(data));
  }

  @override
  void close() {
    _out.close();
  }
}
