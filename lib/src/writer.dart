import 'dart:convert';
import 'dart:typed_data';

import 'platform_stub.dart' if (dart.library.io) 'platform_vm.dart';
import 'tables.dart';

const int _wArrayFirst = 0;
const int _wObjectKeyFirst = 1;
const int _wArrayNext = 2;
const int _wObjectKeyNext = 3;
const int _wObjectValue = 4;

/// Streaming, zero-Map UTF-8 JSON serializer — the write-side counterpart to
/// `KochReader`.
///
/// Writes JSON objects, arrays, and typed primitives directly into a reusable
/// [Uint8List] buffer using `koch`'s Ryu double formatter, two-digit integer
/// writer, and unrolled ASCII/UTF-8 string escaper — avoiding intermediate
/// `toJson()` `Map<String, dynamic>` allocations.
///
/// ```dart
/// final writer = KochWriter();
/// writer
///   ..beginObject()
///   ..writeIntField('id', 42)
///   ..writeStringField('status', 'ok')
///   ..writeDoubleField('amount', 19.99)
///   ..endObject();
/// final bytes = writer.takeBytes();
/// ```
///
/// For hot serialization loops with fixed schemas, pre-encode keys once with
/// [encodeKey] and emit them via [writeRawKey] to skip per-object key escaping.
final class KochWriter {
  /// Creates a UTF-8 JSON writer with an initial buffer capacity of
  /// [initialCapacity] bytes and a maximum container nesting limit of
  /// [maxDepth].
  KochWriter({
    int initialCapacity = 4096,
    this.maxDepth = 512,
    this.toEncodable,
  })  : _buf = Uint8List(initialCapacity < 64 ? 64 : initialCapacity),
        _stack = Uint8List(maxDepth < 1 ? 1 : maxDepth) {
    if (maxDepth < 1) {
      throw RangeError.value(maxDepth, 'maxDepth', 'must be at least 1');
    }
    _writeMapEntryFn = _writeMapEntry;
  }

  /// Maximum allowed container nesting depth.
  final int maxDepth;

  /// Optional fallback converter used by [writeValue] for custom Dart objects.
  final Object? Function(Object? nonEncodable)? toEncodable;

  Uint8List _buf;
  int _pos = 0;
  final Uint8List _stack;
  int _depth = 0;

  final ByteData _floatBits = ByteData(8);
  final List<Object> _seen = <Object>[];
  late final void Function(Object?, Object?) _writeMapEntryFn;
  bool _mapFirst = true;
  Object? _currentMap;

  /// Pre-encodes [key] as a UTF-8 JSON property prefix (`"key":`) for repeated
  /// zero-scan emission with [writeRawKey].
  static Uint8List encodeKey(String key) {
    final w = KochWriter(initialCapacity: key.length + 8);
    w._writeStringWithColonRaw(key);
    final len = w._pos;
    final out = Uint8List(len);
    out.setRange(0, len, w._buf);
    return out;
  }

  /// Number of UTF-8 bytes currently written into the internal buffer.
  int get length => _pos;

  /// Current open container nesting depth (`0` at root).
  int get depth => _depth;

  /// Resets the writer to an empty state while retaining its internal buffer.
  void reset() {
    _pos = 0;
    _depth = 0;
    _seen.clear();
    _currentMap = null;
  }

  /// Returns a freshly allocated standalone [Uint8List] containing the written
  /// UTF-8 JSON bytes and resets the writer for reuse.
  ///
  /// Throws a [StateError] if any object or array container is still open.
  Uint8List takeBytes() {
    if (_depth != 0) {
      throw StateError('Cannot takeBytes() with $_depth unclosed container(s)');
    }
    final len = _pos;
    final out = Uint8List(len);
    out.setRange(0, len, _buf);
    _pos = 0;
    _seen.clear();
    _currentMap = null;
    if (_buf.length > 262144) {
      _buf = Uint8List(65536);
    }
    return out;
  }

  /// Returns a zero-copy view of the written UTF-8 JSON bytes valid until the
  /// next write or [reset].
  ///
  /// Throws a [StateError] if any object or array container is still open.
  Uint8List viewBytes() {
    if (_depth != 0) {
      throw StateError('Cannot viewBytes() with $_depth unclosed container(s)');
    }
    return Uint8List.sublistView(_buf, 0, _pos);
  }

  /// Writes `{` and opens a JSON object container.
  @pragma('vm:prefer-inline')
  void beginObject() {
    _prepareValue();
    if (_depth >= maxDepth) {
      throw StateError('Maximum nesting depth ($maxDepth) exceeded');
    }
    _stack[_depth++] = _wObjectKeyFirst;
    _ensure(1);
    _buf[_pos++] = 0x7B; // '{'
  }

  /// Writes `}` and closes the current JSON object container.
  @pragma('vm:prefer-inline')
  void endObject() {
    if (_depth == 0) throw StateError('Not inside a JSON object');
    final top = _stack[_depth - 1];
    if (top != _wObjectKeyFirst && top != _wObjectKeyNext) {
      throw StateError(
        top == _wObjectValue
            ? 'Cannot close object before writing value for pending key'
            : 'Not inside a JSON object',
      );
    }
    _depth--;
    _ensure(1);
    _buf[_pos++] = 0x7D; // '}'
  }

  /// Writes `[` and opens a JSON array container.
  @pragma('vm:prefer-inline')
  void beginArray() {
    _prepareValue();
    if (_depth >= maxDepth) {
      throw StateError('Maximum nesting depth ($maxDepth) exceeded');
    }
    _stack[_depth++] = _wArrayFirst;
    _ensure(1);
    _buf[_pos++] = 0x5B; // '['
  }

  /// Writes `]` and closes the current JSON array container.
  @pragma('vm:prefer-inline')
  void endArray() {
    if (_depth == 0) throw StateError('Not inside a JSON array');
    final top = _stack[_depth - 1];
    if (top != _wArrayFirst && top != _wArrayNext) {
      throw StateError('Not inside a JSON array');
    }
    _depth--;
    _ensure(1);
    _buf[_pos++] = 0x5D; // ']'
  }

  /// Writes a property [key] followed by `:` inside the current JSON object,
  /// inserting a leading `,` when needed.
  @pragma('vm:prefer-inline')
  void writeKey(String key) {
    _prepareKey();
    _writeStringWithColonRaw(key);
  }

  /// Writes a pre-encoded `"key":` byte slice created by [encodeKey] inside the
  /// current JSON object, inserting a leading `,` when needed.
  @pragma('vm:prefer-inline')
  void writeRawKey(Uint8List encodedKey) {
    _prepareKey();
    final len = encodedKey.length;
    _ensure(len);
    final b = _buf;
    var p = _pos;
    if (len <= 16) {
      for (var i = 0; i < len; i++) {
        b[p + i] = encodedKey[i];
      }
    } else {
      b.setRange(p, p + len, encodedKey);
    }
    _pos = p + len;
  }

  /// Writes a JSON `null` value.
  @pragma('vm:prefer-inline')
  void writeNull() {
    _prepareValue();
    _writeNullRaw();
  }

  /// Writes a JSON boolean (`true` or `false`).
  @pragma('vm:prefer-inline')
  void writeBool(bool value) {
    _prepareValue();
    _writeBoolRaw(value);
  }

  /// Writes a JSON integer.
  @pragma('vm:prefer-inline')
  void writeInt(int value) {
    _prepareValue();
    _writeIntRaw(value);
  }

  /// Writes a finite IEEE-754 [double] using the pure-Dart Ryu formatter.
  ///
  /// Throws [JsonUnsupportedObjectError] if [value] is `NaN` or infinite.
  @pragma('vm:prefer-inline')
  void writeDouble(double value) {
    _prepareValue();
    _writeDoubleRaw(value);
  }

  /// Writes a JSON string, escaping control characters, quotes, backslashes,
  /// and unpaired surrogates to match `dart:convert`.
  @pragma('vm:prefer-inline')
  void writeString(String value) {
    _prepareValue();
    _writeStringRaw(value);
  }

  /// Writes a property [key] and [String] [value] inside the current object.
  @pragma('vm:prefer-inline')
  void writeStringField(String key, String value) {
    _prepareField();
    _writeStringWithColonRaw(key);
    _writeStringRaw(value);
  }

  /// Writes a property [key] and `int` [value] inside the current object.
  @pragma('vm:prefer-inline')
  void writeIntField(String key, int value) {
    _prepareField();
    _writeStringWithColonRaw(key);
    _writeIntRaw(value);
  }

  /// Writes a property [key] and finite `double` [value] inside the current
  /// object.
  @pragma('vm:prefer-inline')
  void writeDoubleField(String key, double value) {
    _prepareField();
    _writeStringWithColonRaw(key);
    _writeDoubleRaw(value);
  }

  /// Writes a property [key] and `bool` [value] inside the current object.
  @pragma('vm:prefer-inline')
  void writeBoolField(String key, bool value) {
    _prepareField();
    _writeStringWithColonRaw(key);
    _writeBoolRaw(value);
  }

  /// Writes a property [key] with a `null` value inside the current object.
  @pragma('vm:prefer-inline')
  void writeNullField(String key) {
    _prepareField();
    _writeStringWithColonRaw(key);
    _writeNullRaw();
  }

  /// Writes a typed list of finite doubles (such as [Float64List] or
  /// `List<double>`) directly as a JSON array `[v0,v1,...]`.
  void writeDoubleList(List<double> values) {
    _prepareValue();
    final len = values.length;
    _ensure(2);
    _buf[_pos++] = 0x5B; // '['
    if (len > 0) {
      _writeDoubleRaw(values[0]);
      for (var i = 1; i < len; i++) {
        _ensure(33);
        _buf[_pos++] = 0x2C; // ','
        _writeDoubleRawNoEnsure(values[i]);
      }
    }
    _ensure(1);
    _buf[_pos++] = 0x5D; // ']'
  }

  /// Writes a typed list of integers directly as a JSON array `[v0,v1,...]`.
  void writeIntList(List<int> values) {
    _prepareValue();
    final len = values.length;
    _ensure(2);
    _buf[_pos++] = 0x5B; // '['
    if (len > 0) {
      _writeIntRaw(values[0]);
      for (var i = 1; i < len; i++) {
        _ensure(1);
        _buf[_pos++] = 0x2C; // ','
        _writeIntRaw(values[i]);
      }
    }
    _ensure(1);
    _buf[_pos++] = 0x5D; // ']'
  }

  /// Writes an arbitrary JSON-encodable Dart [value] (`null`, `bool`, `int`,
  /// `double`, `String`, `List`, `Map`, or custom object via [toEncodable] /
  /// `toJson()`).
  void writeValue(Object? value) {
    _prepareValue();
    _seen.clear();
    try {
      _writeDynamic(value);
    } finally {
      _seen.clear();
      _currentMap = null;
    }
  }

  @pragma('vm:prefer-inline')
  void _prepareValue() {
    final d = _depth;
    if (d == 0) return;
    final top = _stack[d - 1];
    if (top == _wArrayNext) {
      _ensure(1);
      _buf[_pos++] = 0x2C; // ','
      return;
    }
    if (top == _wArrayFirst) {
      _stack[d - 1] = _wArrayNext;
      return;
    }
    if (top == _wObjectValue) {
      _stack[d - 1] = _wObjectKeyNext;
      return;
    }
    throw StateError('Expected an object key before writing a value');
  }

  @pragma('vm:prefer-inline')
  void _prepareKey() {
    final d = _depth;
    if (d == 0) throw StateError('Cannot write object key outside an object');
    final top = _stack[d - 1];
    if (top == _wObjectKeyNext) {
      _ensure(1);
      _buf[_pos++] = 0x2C; // ','
      _stack[d - 1] = _wObjectValue;
      return;
    }
    if (top == _wObjectKeyFirst) {
      _stack[d - 1] = _wObjectValue;
      return;
    }
    throw StateError(
      top == _wObjectValue
          ? 'Expected a value before writing the next key'
          : 'Cannot write object key inside an array',
    );
  }

  @pragma('vm:prefer-inline')
  void _prepareField() {
    final d = _depth;
    if (d == 0) throw StateError('Cannot write field outside an object');
    final top = _stack[d - 1];
    if (top == _wObjectKeyNext) {
      _ensure(1);
      _buf[_pos++] = 0x2C; // ','
      return;
    }
    if (top == _wObjectKeyFirst) {
      _stack[d - 1] = _wObjectKeyNext;
      return;
    }
    throw StateError(
      top == _wObjectValue
          ? 'Expected a value before writing the next field'
          : 'Cannot write field inside an array',
    );
  }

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

  @pragma('vm:prefer-inline')
  void _writeNullRaw() {
    _ensure(4);
    final b = _buf;
    final p = _pos;
    b[p] = 0x6E; // n
    b[p + 1] = 0x75; // u
    b[p + 2] = 0x6C; // l
    b[p + 3] = 0x6C; // l
    _pos = p + 4;
  }

  @pragma('vm:prefer-inline')
  void _writeBoolRaw(bool value) {
    if (value) {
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
  }

  void _writeIntRaw(int value) {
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
      b[p] = digitPairs[pair];
      b[p + 1] = digitPairs[pair + 1];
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
      b[--cursor] = digitPairs[r + 1];
      b[--cursor] = digitPairs[r];
    }
    if (v >= 10) {
      final r = v * 2;
      b[--cursor] = digitPairs[r + 1];
      b[--cursor] = digitPairs[r];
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
  void _writeDoubleRaw(double value) {
    if (!value.isFinite) {
      throw JsonUnsupportedObjectError(value);
    }
    _ensure(32);
    _writeDoubleRawNoEnsure(value);
  }

  @pragma('vm:prefer-inline')
  void _writeDoubleRawNoEnsure(double value) {
    if (!value.isFinite) {
      throw JsonUnsupportedObjectError(value);
    }
    final nextPos = writeDoubleRyu(value, _buf, _pos, _floatBits, digitPairs);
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

  void _writeStringWithColonRaw(String s) {
    final len = s.length;
    _ensure(len + 3);
    final b = _buf;
    final lut = asciiStringStopLut;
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

  void _writeStringRaw(String s) {
    final len = s.length;
    _ensure(len + 2);
    final b = _buf;
    final lut = asciiStringStopLut;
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
    final lut = asciiStringStopLut;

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
              b[p++] = hexDigits[c >> 4];
              b[p++] = hexDigits[c & 0x0F];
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
          b[p++] = hexDigits[(c >> 12) & 0xF];
          b[p++] = hexDigits[(c >> 8) & 0xF];
          b[p++] = hexDigits[(c >> 4) & 0xF];
          b[p++] = hexDigits[c & 0xF];
          i++;
        } else if (c >= 0xDC00 && c <= 0xDFFF) {
          b[p++] = 0x5C;
          b[p++] = 0x75;
          b[p++] = hexDigits[(c >> 12) & 0xF];
          b[p++] = hexDigits[(c >> 8) & 0xF];
          b[p++] = hexDigits[(c >> 4) & 0xF];
          b[p++] = hexDigits[c & 0xF];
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

  void _writeDynamic(Object? object) {
    if (object == null) {
      _writeNullRaw();
      return;
    }
    if (object is String) {
      _writeStringRaw(object);
      return;
    }
    if (object is int) {
      _writeIntRaw(object);
      return;
    }
    if (object is double) {
      _writeDoubleRaw(object);
      return;
    }
    if (object is bool) {
      _writeBoolRaw(object);
      return;
    }
    if (object is List) {
      _checkCycle(object);
      _ensure(2);
      _buf[_pos++] = 0x5B; // '['
      final len = object.length;
      if (len > 0) {
        _writeDynamic(object[0]);
        for (var i = 1; i < len; i++) {
          _ensure(1);
          _buf[_pos++] = 0x2C; // ','
          _writeDynamic(object[i]);
        }
      }
      _ensure(1);
      _buf[_pos++] = 0x5D; // ']'
      _seen.removeLast();
      return;
    }
    if (object is Map) {
      _checkCycle(object);
      _ensure(2);
      _buf[_pos++] = 0x7B; // '{'
      if (object.isNotEmpty) {
        final prevFirst = _mapFirst;
        final prevMap = _currentMap;
        _mapFirst = true;
        _currentMap = object;
        object.forEach(_writeMapEntryFn);
        _mapFirst = prevFirst;
        _currentMap = prevMap;
      }
      _ensure(1);
      _buf[_pos++] = 0x7D; // '}'
      _seen.removeLast();
      return;
    }
    _checkCycle(object);
    Object? converted;
    try {
      final fn = toEncodable;
      converted = fn != null ? fn(object) : (object as dynamic).toJson();
    } catch (e) {
      throw JsonUnsupportedObjectError(object, cause: e);
    }
    _writeDynamic(converted);
    _seen.removeLast();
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
    _writeStringWithColonRaw(key);
    _writeDynamic(value);
  }
}
