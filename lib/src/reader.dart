import 'dart:typed_data';

import 'key_set.dart';
import 'platform_stub.dart' if (dart.library.io) 'platform_vm.dart';
import 'tables.dart';

const int _maxInlineIntDigits = identical(0, 0.0) ? 15 : 18;
const int _maxClingerMantissa = 9007199254740991;

final Uint8List _emptyBytes = Uint8List(0);

// Container stack entry states (bit 0: 0 = array, 1 = object; bit 1: 0 = first item, 1 = after item).
const int _stateArrayFirst = 0;
const int _stateObjectFirst = 1;
const int _stateArrayNext = 2;
const int _stateObjectNext = 3;

/// Token kind at the current cursor position of a [KochReader].
enum JsonToken {
  /// Opening brace `{` of a JSON object.
  objectStart,

  /// Opening bracket `[` of a JSON array.
  arrayStart,

  /// Opening quote `"` of a JSON string.
  string,

  /// Start of a JSON number (`-` or `0`–`9`).
  number,

  /// Start of a JSON boolean (`true` or `false`).
  boolean,

  /// Start of a JSON `null` literal.
  nullValue,
}

/// Forward-only, zero-Map On-Demand JSON reader over UTF-8 [Uint8List].
///
/// Enforces strict RFC 8259 syntax and strict UTF-8 validation (including inside
/// [skipValue]) without allocating intermediate `Map` or `List` containers.
///
/// ```dart
/// final reader = KochReader(bytes);
/// reader.beginObject();
/// for (String? key; (key = reader.nextKey()) != null;) {
///   switch (key) {
///     case 'id':
///       id = reader.readInt();
///     case 'score':
///       score = reader.readDouble();
///     default:
///       reader.skipValue();
///   }
/// }
/// reader.expectEnd();
/// ```
///
/// Reuse a single [KochReader] across payloads with [reset] to keep its key
/// interning cache and scratch buffers warm. Call [detach] when done to release
/// any reference to a large input buffer.
final class KochReader {
  /// Creates a reader optionally positioned at the start of [bytes], enforcing
  /// a container nesting limit of [maxDepth].
  ///
  /// Throws a [RangeError] if [maxDepth] is less than `1`.
  KochReader([Uint8List? bytes, this.maxDepth = 512])
      : _stack = Uint8List(maxDepth + 1) {
    if (maxDepth < 1) {
      throw RangeError.value(maxDepth, 'maxDepth', 'must be at least 1');
    }
    if (bytes != null) {
      reset(bytes);
    }
  }

  /// Maximum allowed container nesting depth.
  final int maxDepth;

  Uint8List _bytes = _emptyBytes;
  ByteData? _byteData;
  int _pos = 0;
  int _len = 0;

  final Uint8List _stack;
  int _depth = 0;

  Uint8List _scratch8 = Uint8List(256);
  Uint16List _scratch16 = Uint16List(256);
  Float64List _f64Scratch = Float64List(64);
  final ByteData _floatBits = ByteData(8);
  final KeyCache _keyCache = KeyCache();

  /// Current byte offset in the input buffer.
  int get offset => _pos;

  /// Current container nesting depth (0 at root).
  int get depth => _depth;

  /// Resets the cursor to read a new UTF-8 JSON buffer while retaining internal
  /// scratch buffers and the object key cache.
  void reset(Uint8List bytes) {
    _bytes = bytes;
    _pos = 0;
    _len = bytes.length;
    _depth = 0;
    _byteData = _len >= 256 ? ByteData.sublistView(bytes) : null;
    if (_pos < _len && bytes[_pos] <= 0x20) _skipWhitespace();
  }

  /// Eagerly decodes the entire UTF-8 [bytes] payload into standard Dart values
  /// and detaches the buffer afterward.
  Object? decodeAll(Uint8List bytes) {
    _bytes = bytes;
    _pos = 0;
    _len = bytes.length;
    _depth = 0;
    _byteData = _len >= 256 ? ByteData.sublistView(bytes) : null;
    try {
      if (_pos < _len && bytes[_pos] <= 0x20) _skipWhitespace();
      if (_pos >= _len) _fail('Unexpected end of input');
      final result = _parseValue(0);
      if (_pos < _len && bytes[_pos] <= 0x20) _skipWhitespace();
      if (_pos != _len) _fail('Unexpected trailing character');
      return result;
    } finally {
      _bytes = _emptyBytes;
      _byteData = null;
    }
  }

  /// Releases the reference to the input buffer after finishing a read.
  void detach() {
    _bytes = _emptyBytes;
    _byteData = null;
    _pos = 0;
    _len = 0;
    _depth = 0;
    if (_f64Scratch.length > 65536) {
      _f64Scratch = Float64List(64);
    }
  }

  /// Verifies that no containers remain open and only JSON whitespace follows.
  void expectEnd() {
    if (_depth != 0) _fail('Unclosed container at end of input');
    if (_pos < _len && _bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos != _len) _fail('Unexpected trailing character');
  }

  /// Advances past any JSON whitespace at root level and returns `true` if
  /// another JSON value is available in the buffer.
  ///
  /// Useful for iterating NDJSON (JSON Lines) or whitespace-delimited JSON
  /// sequences with a single [KochReader]:
  ///
  /// ```dart
  /// final reader = KochReader(ndjsonBytes);
  /// while (reader.hasNext()) {
  ///   reader.beginObject();
  ///   // ...
  /// }
  /// ```
  ///
  /// Throws a [FormatException] if called while a container is still open.
  bool hasNext() {
    if (_depth != 0) _fail('Unclosed container before next document');
    if (_pos < _len && _bytes[_pos] <= 0x20) _skipWhitespace();
    return _pos < _len;
  }

  /// Peeks the [JsonToken] at the current cursor position without consuming it.
  JsonToken peek() {
    if (_pos >= _len) _fail('Unexpected end of input');
    final b = _bytes[_pos];
    switch (b) {
      case 0x7B:
        return JsonToken.objectStart;
      case 0x5B:
        return JsonToken.arrayStart;
      case 0x22:
        return JsonToken.string;
      case 0x74:
      case 0x66:
        return JsonToken.boolean;
      case 0x6E:
        return JsonToken.nullValue;
      case 0x2D:
      case 0x30:
      case 0x31:
      case 0x32:
      case 0x33:
      case 0x34:
      case 0x35:
      case 0x36:
      case 0x37:
      case 0x38:
      case 0x39:
        return JsonToken.number;
      default:
        _fail('Unexpected character');
    }
  }

  /// Consumes `{` and enters an object. Iterate members with [nextKey].
  @pragma('vm:prefer-inline')
  void beginObject() {
    if (_pos >= _len || _bytes[_pos] != 0x7B) {
      _fail('Expected "{"');
    }
    if (_depth >= maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    _stack[_depth++] = _stateObjectFirst;
    _pos++;
    if (_pos < _len && _bytes[_pos] <= 0x20) _skipWhitespace();
  }

  /// Advances to the next property in the current object and returns its key,
  /// consuming `:` so the cursor sits at the property's value.
  ///
  /// Returns `null` after consuming the closing `}`.
  @pragma('vm:prefer-inline')
  String? nextKey() {
    if (_depth == 0 || (_stack[_depth - 1] & 1) == 0) {
      _fail('Not inside a JSON object');
    }
    final bytes = _bytes;
    final len = _len;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated object');

    final state = _stack[_depth - 1];
    final b = bytes[_pos];
    if (state == _stateObjectFirst) {
      if (b == 0x7D) {
        _pos++;
        _depth--;
        return null;
      }
      _stack[_depth - 1] = _stateObjectNext;
    } else {
      if (b == 0x7D) {
        _pos++;
        _depth--;
        return null;
      }
      if (b != 0x2C) _fail('Expected "," or "}" in object');
      _pos++;
      if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    }

    if (_pos >= len || bytes[_pos] != 0x22) {
      _fail('Expected property name string');
    }
    final key = supportsPackedKeyCache ? _parseKey() : _parseString();

    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len || bytes[_pos] != 0x3A) {
      _fail('Expected ":" after property name');
    }
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Expected value after ":"');
    return key;
  }

  /// Advances to the next property in the current object and matches its key
  /// directly against [keys] without allocating or interning a [String],
  /// consuming `:` so the cursor sits at the property's value.
  ///
  /// Returns the 0-based index of the matched key in [keys],
  /// [KochKeySet.unknown] (`-2`) if the key is not in [keys] (its value must
  /// still be read or skipped with [skipValue]), or [KochKeySet.end] (`-1`)
  /// after consuming the closing `}`.
  @pragma('vm:prefer-inline')
  int nextKeyId(KochKeySet keys) {
    if (_depth == 0 || (_stack[_depth - 1] & 1) == 0) {
      _fail('Not inside a JSON object');
    }
    final bytes = _bytes;
    final len = _len;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated object');

    final state = _stack[_depth - 1];
    final b = bytes[_pos];
    if (state == _stateObjectFirst) {
      if (b == 0x7D) {
        _pos++;
        _depth--;
        return KochKeySet.end;
      }
      _stack[_depth - 1] = _stateObjectNext;
    } else {
      if (b == 0x7D) {
        _pos++;
        _depth--;
        return KochKeySet.end;
      }
      if (b != 0x2C) _fail('Expected "," or "}" in object');
      _pos++;
      if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    }

    if (_pos >= len || bytes[_pos] != 0x22) {
      _fail('Expected property name string');
    }

    final start = _pos + 1;
    final bd = _byteData;
    final end = scanAsciiString(bytes, bd, start, len);
    final int id;
    if (end < len && bytes[end] == 0x22) {
      _pos = end + 1;
      id = keys.matchAscii(bytes, bd, start, end, len);
    } else {
      final decoded = _parseStringSlow(start, end);
      id = keys.lookupString(decoded);
    }

    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len || bytes[_pos] != 0x3A) {
      _fail('Expected ":" after property name');
    }
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Expected value after ":"');
    return id;
  }

  /// Consumes `[` and enters an array. Iterate elements with [nextElement].
  @pragma('vm:prefer-inline')
  void beginArray() {
    if (_pos >= _len || _bytes[_pos] != 0x5B) {
      _fail('Expected "["');
    }
    if (_depth >= maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    _stack[_depth++] = _stateArrayFirst;
    _pos++;
    if (_pos < _len && _bytes[_pos] <= 0x20) _skipWhitespace();
  }

  /// Advances to the next element in the current array.
  ///
  /// Returns `true` with the cursor positioned on the element value, or `false`
  /// after consuming the closing `]`.
  @pragma('vm:prefer-inline')
  bool nextElement() {
    if (_depth == 0 || (_stack[_depth - 1] & 1) != 0) {
      _fail('Not inside a JSON array');
    }
    final bytes = _bytes;
    final len = _len;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated array');

    final state = _stack[_depth - 1];
    final b = bytes[_pos];
    if (state == _stateArrayFirst) {
      if (b == 0x5D) {
        _pos++;
        _depth--;
        return false;
      }
      _stack[_depth - 1] = _stateArrayNext;
      return true;
    }

    if (b == 0x5D) {
      _pos++;
      _depth--;
      return false;
    }
    if (b != 0x2C) _fail('Expected "," or "]" in array');
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated array');
    return true;
  }

  /// Reads a strict RFC 8259 JSON string at the current position.
  ///
  /// Throws a [FormatException] if the next token is not a string, contains
  /// invalid escapes/control characters, or contains invalid UTF-8 bytes.
  String readString() {
    if (_pos >= _len || _bytes[_pos] != 0x22) _fail('Expected string');
    return _parseString();
  }

  /// Reads a JSON boolean (`true` or `false`) at the current position.
  ///
  /// Throws a [FormatException] if the next token is not a valid boolean.
  bool readBool() {
    if (_pos >= _len) _fail('Expected boolean');
    final b = _bytes[_pos];
    if (b == 0x74) return _parseTrue();
    if (b == 0x66) return _parseFalse();
    _fail('Expected boolean');
  }

  /// Consumes a JSON `null` literal at the current position.
  ///
  /// Throws a [FormatException] if the next token is not `null`.
  void readNull() {
    if (_pos >= _len || _bytes[_pos] != 0x6E) _fail('Expected null');
    _parseNull();
  }

  /// Reads a strict RFC 8259 integer at the current position.
  ///
  /// Throws a [FormatException] if the token is not an integer, has a
  /// fractional or exponent part, or overflows Dart's `int` range.
  int readInt() {
    final bytes = _bytes;
    final len = _len;
    final start = _pos;
    var pos = start;
    if (pos >= len) _fail('Expected integer');

    var negative = false;
    if (bytes[pos] == 0x2D) {
      negative = true;
      pos++;
      if (pos >= len) _failAt('Invalid integer', pos);
    }

    final first = bytes[pos];
    var value = 0;
    var digits = 0;
    if (first == 0x30) {
      pos++;
      digits = 1;
      if (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        _failAt('Leading zero in number', pos);
      }
    } else if (first >= 0x31 && first <= 0x39) {
      value = first - 0x30;
      digits = 1;
      pos++;
      while (pos < len) {
        final d = bytes[pos] ^ 0x30;
        if (d > 9) break;
        if (digits < _maxInlineIntDigits) {
          value = value * 10 + d;
        }
        digits++;
        pos++;
      }
    } else {
      _failAt('Expected integer', pos);
    }

    if (pos < len) {
      final next = bytes[pos];
      if (next == 0x2E || next == 0x65 || next == 0x45) {
        _failAt('Expected integer, found floating-point number', pos);
      }
    }

    _pos = pos;
    if (digits <= _maxInlineIntDigits) {
      return negative ? -value : value;
    }
    final parsed = int.tryParse(String.fromCharCodes(bytes, start, pos));
    if (parsed == null) _failAt('Integer overflow', start);
    return parsed;
  }

  /// Reads a strict RFC 8259 number (integer or float) directly as an unboxed [double].
  double readDouble() {
    final bytes = _bytes;
    final len = _len;
    final start = _pos;
    var pos = start;
    if (pos >= len) _fail('Expected number');

    var negative = false;
    if (bytes[pos] == 0x2D) {
      negative = true;
      pos++;
      if (pos >= len) _failAt('Invalid number', pos);
    }

    final first = bytes[pos];
    var mantissa = 0;
    var sigDigits = 0;
    var exp10 = 0;
    var truncated = false;

    if (first == 0x30) {
      pos++;
      if (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        _failAt('Leading zero in number', pos);
      }
    } else if (first >= 0x31 && first <= 0x39) {
      mantissa = first - 0x30;
      pos++;
      final intStart = pos;
      final limit = intStart + (_maxInlineIntDigits - 1);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = bytes[pos] ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      sigDigits = 1 + (pos - intStart);
      if (pos == fastEnd) {
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          exp10++;
          if (d != 0) truncated = true;
          pos++;
        }
      }
    } else {
      _failAt('Expected digit in number', pos);
    }

    if (pos < len && bytes[pos] == 0x2E) {
      pos++;
      if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
        _failAt('Expected digit after decimal point', pos);
      }
      if (mantissa == 0) {
        while (pos < len && bytes[pos] == 0x30) {
          exp10--;
          pos++;
        }
      }
      final fracStart = pos;
      final limit = fracStart + (_maxInlineIntDigits - sigDigits);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = bytes[pos] ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      final added = pos - fracStart;
      sigDigits += added;
      exp10 -= added;
      if (pos == fastEnd) {
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          if (d != 0) truncated = true;
          pos++;
        }
      }
    }

    if (pos < len) {
      final e = bytes[pos];
      if (e == 0x65 || e == 0x45) {
        pos++;
        var expNeg = false;
        if (pos < len) {
          final sign = bytes[pos];
          if (sign == 0x2D) {
            expNeg = true;
            pos++;
          } else if (sign == 0x2B) {
            pos++;
          }
        }
        if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
          _failAt('Expected digit in exponent', pos);
        }
        var expVal = 0;
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          if (expVal < 10000) expVal = expVal * 10 + d;
          pos++;
        }
        exp10 += expNeg ? -expVal : expVal;
      }
    }

    _pos = pos;
    if (mantissa == 0) return negative ? -0.0 : 0.0;
    if (!truncated) {
      if (mantissa <= _maxClingerMantissa && exp10 >= -22 && exp10 <= 22) {
        final double val = exp10 >= 0
            ? mantissa.toDouble() * pow10Table[exp10]
            : mantissa.toDouble() / pow10Table[-exp10];
        return negative ? -val : val;
      }
      final fast = parseFloatEiselLemire(mantissa, exp10, negative, _floatBits);
      if (fast != null) return fast;
    }
    return double.parse(String.fromCharCodes(bytes, start, pos));
  }

  /// Reads a strict RFC 8259 number as `int` or `double` (matching `dart:convert`).
  num readNum() => _parseNumber();

  /// Reads a JSON array of numbers directly into an unboxed [Float64List].
  ///
  /// Avoids per-element `double` heap boxing compared to decoding into a
  /// `List<dynamic>`. Throws a [FormatException] if the token is not a valid
  /// array of RFC 8259 numbers or exceeds [maxDepth].
  Float64List readDoubleList() {
    final bytes = _bytes;
    final len = _len;
    if (_pos >= len || bytes[_pos] != 0x5B) _fail('Expected "["');
    if (_depth >= maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated array');
    if (bytes[_pos] == 0x5D) {
      _pos++;
      return Float64List(0);
    }

    var buf = _f64Scratch;
    var cap = buf.length;
    var count = 0;
    while (true) {
      final v = readDouble();
      if (count == cap) {
        final next = Float64List(cap << 1);
        next.setRange(0, count, buf);
        buf = next;
        _f64Scratch = next;
        cap = next.length;
      }
      buf[count++] = v;

      if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
      if (_pos >= len) _fail('Unterminated array');
      final sep = bytes[_pos];
      if (sep == 0x2C) {
        _pos++;
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
        continue;
      }
      if (sep == 0x5D) {
        _pos++;
        final out = Float64List(count);
        out.setRange(0, count, buf);
        return out;
      }
      _fail('Expected "," or "]" in array');
    }
  }

  /// Reads a JSON array of integers directly into a typed `List<int>`.
  ///
  /// Throws a [FormatException] if the token is not a valid array of RFC 8259
  /// integers, contains floating-point numbers, overflows Dart's `int` range,
  /// or exceeds [maxDepth].
  List<int> readIntList() {
    final bytes = _bytes;
    final len = _len;
    if (_pos >= len || bytes[_pos] != 0x5B) _fail('Expected "["');
    if (_depth >= maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated array');
    final list = <int>[];
    if (bytes[_pos] == 0x5D) {
      _pos++;
      return list;
    }

    while (true) {
      list.add(readInt());
      if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
      if (_pos >= len) _fail('Unterminated array');
      final sep = bytes[_pos];
      if (sep == 0x2C) {
        _pos++;
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
        continue;
      }
      if (sep == 0x5D) {
        _pos++;
        return list;
      }
      _fail('Expected "," or "]" in array');
    }
  }

  /// Decodes the current value (and any nested containers) into standard Dart
  /// values (`Map`, `List`, `String`, `num`, `bool`, `null`).
  Object? readValue() => _parseValue(_depth);

  /// Skips the current JSON value with **zero object allocations** while
  /// strictly validating RFC 8259 syntax and UTF-8 encoding.
  void skipValue() {
    final bytes = _bytes;
    final len = _len;
    if (_pos >= len) _fail('Unexpected end of input');
    final b0 = bytes[_pos];
    // Fast path for scalar values (avoids touching container stack).
    if (b0 == 0x22) {
      _skipString();
      return;
    }
    if (b0 != 0x7B && b0 != 0x5B) {
      _skipScalar(b0);
      return;
    }

    // Iterative container skip using the reusable _stack (zero recursion frames).
    final baseDepth = _depth;
    final stack = _stack;
    var d = baseDepth;

    // Push root container to skip.
    if (d >= maxDepth) _fail('Maximum nesting depth ($maxDepth) exceeded');
    stack[d++] = b0 == 0x7B ? 1 : 0; // 1 = object, 0 = array
    _pos++;
    if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
    if (_pos >= len) _fail('Unterminated container');

    // Handle immediate empty {} or [].
    final close0 = b0 == 0x7B ? 0x7D : 0x5D;
    if (bytes[_pos] == close0) {
      _pos++;
      return;
    }

    while (d > baseDepth) {
      final isObj = stack[d - 1] == 1;
      if (isObj) {
        if (_pos >= len || bytes[_pos] != 0x22) {
          _fail('Expected property name string');
        }
        _skipString();
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
        if (_pos >= len || bytes[_pos] != 0x3A) {
          _fail('Expected ":" after property name');
        }
        _pos++;
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
      }
      if (_pos >= len) _fail('Unexpected end of input');

      final b = bytes[_pos];
      if (b == 0x7B || b == 0x5B) {
        if (d >= maxDepth) _fail('Maximum nesting depth ($maxDepth) exceeded');
        final childIsObj = b == 0x7B;
        _pos++;
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
        if (_pos >= len) _fail('Unterminated container');
        if (bytes[_pos] == (childIsObj ? 0x7D : 0x5D)) {
          _pos++;
          // Empty child container counts as a completed value; fall through to separator check.
        } else {
          stack[d++] = childIsObj ? 1 : 0;
          continue;
        }
      } else if (b == 0x22) {
        _skipString();
      } else {
        _skipScalar(b);
      }

      // Close completed containers until we see ',' or unwind back to baseDepth.
      while (d > baseDepth) {
        if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
        if (_pos >= len) _fail('Unterminated container');
        final sep = bytes[_pos];
        if (sep == 0x2C) {
          _pos++;
          if (_pos < len && bytes[_pos] <= 0x20) _skipWhitespace();
          break;
        }
        final expectedClose = stack[d - 1] == 1 ? 0x7D : 0x5D;
        if (sep == expectedClose) {
          _pos++;
          d--;
          continue;
        }
        _fail('Expected "," or closing delimiter');
      }
    }
  }

  @pragma('vm:prefer-inline')
  void _skipScalar(int b) {
    switch (b) {
      case 0x74:
        _parseTrue();
      case 0x66:
        _parseFalse();
      case 0x6E:
        _parseNull();
      case 0x2D:
      case 0x30:
      case 0x31:
      case 0x32:
      case 0x33:
      case 0x34:
      case 0x35:
      case 0x36:
      case 0x37:
      case 0x38:
      case 0x39:
        _skipNumber();
      default:
        _fail('Unexpected character');
    }
  }

  @pragma('vm:prefer-inline')
  void _skipString() {
    final bytes = _bytes;
    final bd = _byteData;
    final len = _len;
    var pos = scanAsciiString(bytes, bd, _pos + 1, len);
    if (pos < len && bytes[pos] == 0x22) {
      _pos = pos + 1;
      return;
    }
    _skipStringSlow(pos);
  }

  void _skipStringSlow(int pos) {
    final bytes = _bytes;
    final bd = _byteData;
    final len = _len;

    while (pos < len) {
      final b = bytes[pos];
      final cls = stringStopLut[b];
      if (cls == 0) {
        pos = scanAsciiString(bytes, bd, pos + 1, len);
        continue;
      }
      if (cls == 1) {
        _pos = pos + 1;
        return;
      }
      if (cls == 2) {
        pos++;
        if (pos >= len) _failAt('Unterminated escape sequence', pos);
        final esc = bytes[pos++];
        if (escapeLut[esc] != 0) continue;
        if (esc == 0x75) {
          if (pos + 4 > len) _failAt('Truncated unicode escape', pos);
          final valid = (hexLut[bytes[pos]] |
                  hexLut[bytes[pos + 1]] |
                  hexLut[bytes[pos + 2]] |
                  hexLut[bytes[pos + 3]]) >=
              0;
          if (!valid) _failAt('Invalid hex digit in unicode escape', pos);
          pos += 4;
          continue;
        }
        _failAt('Invalid escape character', pos - 1);
      }
      if (cls == 3) {
        if (b >= 0xC2 && b <= 0xDF) {
          if (pos + 1 >= len) _failAt('Truncated UTF-8 sequence', pos);
          if ((bytes[pos + 1] & 0xC0) != 0x80) {
            _failAt('Invalid UTF-8 continuation', pos + 1);
          }
          pos += 2;
        } else if (b >= 0xE0 && b <= 0xEF) {
          var lead = b;
          while (true) {
            if (pos + 2 >= len) _failAt('Truncated UTF-8 sequence', pos);
            final b1 = bytes[pos + 1];
            final b2 = bytes[pos + 2];
            if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) {
              _failAt('Invalid UTF-8 continuation', pos + 1);
            }
            if ((lead == 0xE0 && b1 < 0xA0) || (lead == 0xED && b1 >= 0xA0)) {
              _failAt('Invalid UTF-8 sequence', pos);
            }
            pos += 3;
            if (pos >= len) break;
            lead = bytes[pos];
            if (lead < 0xE0 || lead > 0xEF) break;
          }
        } else if (b >= 0xF0 && b <= 0xF4) {
          if (pos + 3 >= len) _failAt('Truncated UTF-8 sequence', pos);
          final b1 = bytes[pos + 1];
          final b2 = bytes[pos + 2];
          final b3 = bytes[pos + 3];
          if ((b1 & 0xC0) != 0x80 ||
              (b2 & 0xC0) != 0x80 ||
              (b3 & 0xC0) != 0x80) {
            _failAt('Invalid UTF-8 continuation', pos + 1);
          }
          if ((b == 0xF0 && b1 < 0x90) || (b == 0xF4 && b1 >= 0x90)) {
            _failAt('Invalid UTF-8 sequence', pos);
          }
          pos += 4;
        } else {
          _failAt('Invalid UTF-8 lead byte', pos);
        }
        continue;
      }
      _failAt('Unescaped control character in string', pos);
    }
    _failAt('Unterminated string', pos);
  }

  void _skipNumber() {
    final bytes = _bytes;
    final len = _len;
    var pos = _pos;
    if (bytes[pos] == 0x2D) {
      pos++;
      if (pos >= len) _failAt('Invalid number', pos);
    }
    final first = bytes[pos];
    if (first == 0x30) {
      pos++;
      if (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        _failAt('Leading zero in number', pos);
      }
    } else if (first >= 0x31 && first <= 0x39) {
      pos++;
      while (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        pos++;
      }
    } else {
      _failAt('Expected digit in number', pos);
    }
    if (pos < len && bytes[pos] == 0x2E) {
      pos++;
      if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
        _failAt('Expected digit after decimal point', pos);
      }
      pos++;
      while (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        pos++;
      }
    }
    if (pos < len) {
      final e = bytes[pos];
      if (e == 0x65 || e == 0x45) {
        pos++;
        if (pos < len && (bytes[pos] == 0x2B || bytes[pos] == 0x2D)) pos++;
        if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
          _failAt('Expected digit in exponent', pos);
        }
        pos++;
        while (pos < len && (bytes[pos] ^ 0x30) <= 9) {
          pos++;
        }
      }
    }
    _pos = pos;
  }

  @pragma('vm:prefer-inline')
  void _skipWhitespace() {
    final bytes = _bytes;
    final len = _len;
    var pos = _pos;
    while (pos < len) {
      final b = bytes[pos];
      if (b == 0x20) {
        pos++;
        continue;
      }
      if (b == 0x0A || b == 0x0D || b == 0x09) {
        pos++;
        continue;
      }
      break;
    }
    _pos = pos;
  }

  Object? _parseValue(int depth) {
    if (_pos >= _len) _fail('Unexpected end of input');
    final b = _bytes[_pos];
    switch (b) {
      case 0x22:
        return _parseString();
      case 0x7B:
        return _parseObject(depth);
      case 0x5B:
        return _parseArray(depth);
      case 0x74:
        return _parseTrue();
      case 0x66:
        return _parseFalse();
      case 0x6E:
        return _parseNull();
      case 0x2D:
      case 0x30:
      case 0x31:
      case 0x32:
      case 0x33:
      case 0x34:
      case 0x35:
      case 0x36:
      case 0x37:
      case 0x38:
      case 0x39:
        return _parseNumber();
      default:
        _fail('Unexpected character');
    }
  }

  Map<String, dynamic> _parseObject(int depth) {
    final nextDepth = depth + 1;
    if (nextDepth > maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    final bytes = _bytes;
    final bd = _byteData;
    final len = _len;
    var pos = _pos + 1; // consume '{'
    if (pos >= len) _failAt('Unterminated object', pos);
    var b = bytes[pos];
    if (b <= 0x20) {
      if (b == 0x0A) {
        pos++;
        if (pos >= len) _failAt('Unterminated object', pos);
        b = bytes[pos];
      }
      if (b == 0x20) {
        if (bd != null) {
          final end4 = len - 4;
          while (pos <= end4 && bd.getUint32(pos, Endian.little) == 0x20202020) {
            pos += 4;
          }
        }
        while (pos < len && bytes[pos] == 0x20) {
          pos++;
        }
        if (pos >= len) _failAt('Unterminated object', pos);
        b = bytes[pos];
      }
      while (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
        pos++;
        if (pos >= len) _failAt('Unterminated object', pos);
        b = bytes[pos];
      }
    }

    final map = <String, dynamic>{};
    if (b == 0x7D) {
      _pos = pos + 1;
      return map;
    }

    while (true) {
      if (b != 0x22) {
        _failAt('Expected property name string', pos);
      }
      _pos = pos;
      final key = supportsPackedKeyCache ? _parseKey() : _parseString();
      pos = _pos;

      if (pos >= len) _failAt('Expected ":" after property name', pos);
      b = bytes[pos];
      if (b != 0x3A) {
        while (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
          pos++;
          if (pos >= len) _failAt('Expected ":" after property name', pos);
          b = bytes[pos];
        }
        if (b != 0x3A) _failAt('Expected ":" after property name', pos);
      }
      pos++; // consume ':'

      if (pos >= len) _failAt('Expected value after ":"', pos);
      var vb = bytes[pos];
      if (vb <= 0x20) {
        if (vb == 0x20) {
          pos++;
          if (pos >= len) _failAt('Expected value after ":"', pos);
          vb = bytes[pos];
        }
        while (vb == 0x20 || vb == 0x0A || vb == 0x0D || vb == 0x09) {
          pos++;
          if (pos >= len) _failAt('Expected value after ":"', pos);
          vb = bytes[pos];
        }
      }

      // Inline hot-path value dispatch keeping `pos` in register.
      final Object? value;
      if (vb == 0x22) {
        _pos = pos;
        value = _parseString();
        pos = _pos;
      } else if (vb >= 0x31 && vb <= 0x39) {
        // Fast inline positive integer and Clinger decimal float path.
        var v = vb - 0x30;
        var p = pos + 1;
        final fastEnd = pos + 15 < len ? pos + 15 : len;
        while (p < fastEnd) {
          final d = bytes[p] ^ 0x30;
          if (d > 9) break;
          v = v * 10 + d;
          p++;
        }
        if (p < len) {
          final nb = bytes[p];
          if (nb == 0x2C || nb == 0x7D || nb == 0x20 || nb == 0x0A || nb == 0x0D || nb == 0x09) {
            value = v;
            pos = p;
          } else if (nb == 0x2E && p - pos <= 14 && p + 1 < len) {
            var fp = p + 1;
            final d0 = bytes[fp] ^ 0x30;
            if (d0 <= 9) {
              v = v * 10 + d0;
              fp++;
              final fracEnd = pos + 16 < len ? pos + 16 : len;
              while (fp < fracEnd) {
                final d = bytes[fp] ^ 0x30;
                if (d > 9) break;
                v = v * 10 + d;
                fp++;
              }
              if (fp >= len) {
                value = v.toDouble() / pow10Table[fp - p - 1];
                pos = fp;
              } else {
                final tb = bytes[fp];
                if (tb == 0x2C || tb == 0x7D || tb == 0x20 || tb == 0x0A || tb == 0x0D || tb == 0x09) {
                  value = v.toDouble() / pow10Table[fp - p - 1];
                  pos = fp;
                } else {
                  _pos = pos;
                  value = _parseNumber();
                  pos = _pos;
                }
              }
            } else {
              _pos = pos;
              value = _parseNumber();
              pos = _pos;
            }
          } else {
            _pos = pos;
            value = _parseNumber();
            pos = _pos;
          }
        } else {
          value = v;
          pos = p;
        }
      } else if (vb == 0x30 &&
          pos + 1 < len &&
          (bytes[pos + 1] == 0x2C ||
              bytes[pos + 1] == 0x7D ||
              bytes[pos + 1] == 0x20 ||
              bytes[pos + 1] == 0x0A ||
              bytes[pos + 1] == 0x0D ||
              bytes[pos + 1] == 0x09)) {
        value = 0;
        pos++;
      } else if (vb == 0x74 &&
          pos + 4 <= len &&
          bytes[pos + 1] == 0x72 &&
          bytes[pos + 2] == 0x75 &&
          bytes[pos + 3] == 0x65) {
        value = true;
        pos += 4;
      } else if (vb == 0x66 &&
          pos + 5 <= len &&
          bytes[pos + 1] == 0x61 &&
          bytes[pos + 2] == 0x6C &&
          bytes[pos + 3] == 0x73 &&
          bytes[pos + 4] == 0x65) {
        value = false;
        pos += 5;
      } else if (vb == 0x6E &&
          pos + 4 <= len &&
          bytes[pos + 1] == 0x75 &&
          bytes[pos + 2] == 0x6C &&
          bytes[pos + 3] == 0x6C) {
        value = null;
        pos += 4;
      } else if (vb == 0x7B) {
        _pos = pos;
        value = _parseObject(nextDepth);
        pos = _pos;
      } else if (vb == 0x5B) {
        _pos = pos;
        value = _parseArray(nextDepth);
        pos = _pos;
      } else {
        _pos = pos;
        value = _parseValue(nextDepth);
        pos = _pos;
      }

      map[key] = value;

      if (pos >= len) _failAt('Unterminated object', pos);
      var sep = bytes[pos];
      if (sep <= 0x20) {
        if (sep == 0x0A) {
          pos++;
          if (pos >= len) _failAt('Unterminated object', pos);
          sep = bytes[pos];
        }
        if (sep == 0x20) {
          if (bd != null) {
            final end4 = len - 4;
            while (pos <= end4 && bd.getUint32(pos, Endian.little) == 0x20202020) {
              pos += 4;
            }
          }
          while (pos < len && bytes[pos] == 0x20) {
            pos++;
          }
          if (pos >= len) _failAt('Unterminated object', pos);
          sep = bytes[pos];
        }
        while (sep == 0x20 || sep == 0x0A || sep == 0x0D || sep == 0x09) {
          pos++;
          if (pos >= len) _failAt('Unterminated object', pos);
          sep = bytes[pos];
        }
      }

      if (sep == 0x2C) {
        pos++; // consume ','
        if (pos >= len) _failAt('Unterminated object', pos);
        b = bytes[pos];
        if (b <= 0x20) {
          if (b == 0x0A) {
            pos++;
            if (pos >= len) _failAt('Unterminated object', pos);
            b = bytes[pos];
          }
          if (b == 0x20) {
            if (bd != null) {
              final end4 = len - 4;
              while (pos <= end4 &&
                  bd.getUint32(pos, Endian.little) == 0x20202020) {
                pos += 4;
              }
            }
            while (pos < len && bytes[pos] == 0x20) {
              pos++;
            }
            if (pos >= len) _failAt('Unterminated object', pos);
            b = bytes[pos];
          }
          while (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
            pos++;
            if (pos >= len) _failAt('Unterminated object', pos);
            b = bytes[pos];
          }
        }
        continue;
      }
      if (sep == 0x7D) {
        _pos = pos + 1;
        return map;
      }
      _failAt('Expected "," or "}" in object', pos);
    }
  }

  List<dynamic> _parseArray(int depth) {
    final nextDepth = depth + 1;
    if (nextDepth > maxDepth) {
      _fail('Maximum nesting depth ($maxDepth) exceeded');
    }
    final bytes = _bytes;
    final bd = _byteData;
    final len = _len;
    var pos = _pos + 1; // consume '['
    if (pos >= len) _failAt('Unterminated array', pos);
    var b = bytes[pos];
    if (b <= 0x20) {
      if (b == 0x0A) {
        pos++;
        if (pos >= len) _failAt('Unterminated array', pos);
        b = bytes[pos];
      }
      while (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
        pos++;
        if (pos >= len) _failAt('Unterminated array', pos);
        b = bytes[pos];
      }
    }

    final list = <dynamic>[];
    if (b == 0x5D) {
      _pos = pos + 1;
      return list;
    }

    while (true) {
      final Object? item;
      if (b == 0x7B) {
        _pos = pos;
        item = _parseObject(nextDepth);
        pos = _pos;
      } else if (b == 0x22) {
        _pos = pos;
        item = _parseString();
        pos = _pos;
      } else {
        _pos = pos;
        item = _parseValue(nextDepth);
        pos = _pos;
      }
      list.add(item);

      if (pos >= len) _failAt('Unterminated array', pos);
      var sep = bytes[pos];
      if (sep <= 0x20) {
        if (sep == 0x0A) {
          pos++;
          if (pos >= len) _failAt('Unterminated array', pos);
          sep = bytes[pos];
        }
        while (sep == 0x20 || sep == 0x0A || sep == 0x0D || sep == 0x09) {
          pos++;
          if (pos >= len) _failAt('Unterminated array', pos);
          sep = bytes[pos];
        }
      }

      if (sep == 0x2C) {
        pos++;
        if (pos >= len) _failAt('Unterminated array', pos);
        b = bytes[pos];
        if (b <= 0x20) {
          if (b == 0x0A) {
            pos++;
            if (pos >= len) _failAt('Unterminated array', pos);
            b = bytes[pos];
          }
          if (b == 0x20 && bd != null) {
            final end4 = len - 4;
            while (pos <= end4 && bd.getUint32(pos, Endian.little) == 0x20202020) {
              pos += 4;
            }
            if (pos >= len) _failAt('Unterminated array', pos);
            b = bytes[pos];
          }
          while (b == 0x20 || b == 0x0A || b == 0x0D || b == 0x09) {
            pos++;
            if (pos >= len) _failAt('Unterminated array', pos);
            b = bytes[pos];
          }
        }
        continue;
      }
      if (sep == 0x5D) {
        _pos = pos + 1;
        return list;
      }
      _failAt('Expected "," or "]" in array', pos);
    }
  }

  @pragma('vm:prefer-inline')
  bool _parseTrue() {
    final pos = _pos;
    final bytes = _bytes;
    if (pos + 4 <= _len &&
        bytes[pos + 1] == 0x72 &&
        bytes[pos + 2] == 0x75 &&
        bytes[pos + 3] == 0x65) {
      _pos = pos + 4;
      return true;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  bool _parseFalse() {
    final pos = _pos;
    final bytes = _bytes;
    if (pos + 5 <= _len &&
        bytes[pos + 1] == 0x61 &&
        bytes[pos + 2] == 0x6C &&
        bytes[pos + 3] == 0x73 &&
        bytes[pos + 4] == 0x65) {
      _pos = pos + 5;
      return false;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  Null _parseNull() {
    final pos = _pos;
    final bytes = _bytes;
    if (pos + 4 <= _len &&
        bytes[pos + 1] == 0x75 &&
        bytes[pos + 2] == 0x6C &&
        bytes[pos + 3] == 0x6C) {
      _pos = pos + 4;
      return null;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  String _parseKey() {
    final bytes = _bytes;
    final len = _len;
    final start = _pos + 1;
    final fast = _keyCache.tryScanAndLookup(bytes, _byteData, start, len);
    if (fast != null) {
      _pos = _keyCache.nextPos;
      return fast;
    }
    final pos = scanAsciiString(bytes, _byteData, start, len);
    if (pos < len && bytes[pos] == 0x22) {
      _pos = pos + 1;
      return _keyCache.lookupOrInsert(bytes, _byteData, start, pos, len);
    }
    return _parseStringSlow(start, pos);
  }

  @pragma('vm:prefer-inline')
  String _parseString() {
    final bytes = _bytes;
    final len = _len;
    final start = _pos + 1;
    final pos = scanAsciiString(bytes, _byteData, start, len);
    if (pos < len && bytes[pos] == 0x22) {
      _pos = pos + 1;
      if (pos == start) return '';
      return String.fromCharCodes(bytes, start, pos);
    }
    return _parseStringSlow(start, pos);
  }

  String _parseStringSlow(int start, int pos) {
    final bytes = _bytes;
    final bd = _byteData;
    final len = _len;

    var isWide = false;
    final prefixLen = pos - start;
    var s8 = _ensureScratch8(prefixLen + 32);
    var s16 = _scratch16;
    if (prefixLen > 0) {
      s8.setRange(0, prefixLen, bytes, start);
    }
    var out = prefixLen;

    while (pos < len) {
      final b = bytes[pos];
      final cls = stringStopLut[b];
      if (cls == 0) {
        final runEnd = scanAsciiString(bytes, bd, pos + 1, len);
        final runLen = runEnd - pos;
        if (!isWide) {
          if (out + runLen > s8.length) {
            s8 = _ensureScratch8(out + runLen + 64);
          }
          s8.setRange(out, out + runLen, bytes, pos);
        } else {
          if (out + runLen > s16.length) {
            s16 = _ensureScratch16(out + runLen + 64);
          }
          for (var i = 0; i < runLen; i++) {
            s16[out + i] = bytes[pos + i];
          }
        }
        out += runLen;
        pos = runEnd;
        continue;
      }
      if (cls == 1) {
        _pos = pos + 1;
        return isWide
            ? String.fromCharCodes(s16, 0, out)
            : String.fromCharCodes(s8, 0, out);
      }
      if (cls == 2) {
        pos++;
        if (pos >= len) _failAt('Unterminated escape sequence', pos);
        final esc = bytes[pos++];
        final mapped = escapeLut[esc];
        if (mapped != 0) {
          if (!isWide) {
            if (out >= s8.length) s8 = _ensureScratch8(out + 64);
            s8[out++] = mapped;
          } else {
            if (out >= s16.length) s16 = _ensureScratch16(out + 64);
            s16[out++] = mapped;
          }
        } else if (esc == 0x75) {
          if (pos + 4 > len) _failAt('Truncated unicode escape', pos);
          final h0 = hexLut[bytes[pos]];
          final h1 = hexLut[bytes[pos + 1]];
          final h2 = hexLut[bytes[pos + 2]];
          final h3 = hexLut[bytes[pos + 3]];
          final unit = (h0 << 12) | (h1 << 8) | (h2 << 4) | h3;
          if (unit < 0) _failAt('Invalid hex digit in unicode escape', pos);
          pos += 4;
          if (!isWide && unit <= 0xFF) {
            if (out >= s8.length) s8 = _ensureScratch8(out + 64);
            s8[out++] = unit;
          } else {
            if (!isWide) {
              s16 = _promoteToWide(s8, out, out + 64);
              isWide = true;
            } else if (out >= s16.length) {
              s16 = _ensureScratch16(out + 64);
            }
            s16[out++] = unit;
          }
        } else {
          _failAt('Invalid escape character', pos - 1);
        }
        continue;
      }
      if (cls == 3) {
        if (b >= 0xC2 && b <= 0xDF) {
          if (pos + 1 >= len) _failAt('Truncated UTF-8 sequence', pos);
          final b1 = bytes[pos + 1];
          if ((b1 & 0xC0) != 0x80) _failAt('Invalid UTF-8 continuation', pos + 1);
          final cp = ((b & 0x1F) << 6) | (b1 & 0x3F);
          pos += 2;
          if (!isWide && cp <= 0xFF) {
            if (out >= s8.length) s8 = _ensureScratch8(out + 64);
            s8[out++] = cp;
          } else {
            if (!isWide) {
              s16 = _promoteToWide(s8, out, out + 64);
              isWide = true;
            } else if (out >= s16.length) {
              s16 = _ensureScratch16(out + 64);
            }
            s16[out++] = cp;
          }
        } else if (b >= 0xE0 && b <= 0xEF) {
          if (!isWide) {
            s16 = _promoteToWide(s8, out, out + 64);
            isWide = true;
          }
          var lead = b;
          while (true) {
            if (pos + 2 >= len) _failAt('Truncated UTF-8 sequence', pos);
            final b1 = bytes[pos + 1];
            final b2 = bytes[pos + 2];
            if ((b1 & 0xC0) != 0x80 || (b2 & 0xC0) != 0x80) {
              _failAt('Invalid UTF-8 continuation', pos + 1);
            }
            if ((lead == 0xE0 && b1 < 0xA0) || (lead == 0xED && b1 >= 0xA0)) {
              _failAt('Invalid UTF-8 sequence', pos);
            }
            if (out >= s16.length) s16 = _ensureScratch16(out + 64);
            s16[out++] =
                ((lead & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F);
            pos += 3;
            if (pos >= len) break;
            lead = bytes[pos];
            if (lead < 0xE0 || lead > 0xEF) break;
          }
        } else if (b >= 0xF0 && b <= 0xF4) {
          if (pos + 3 >= len) _failAt('Truncated UTF-8 sequence', pos);
          final b1 = bytes[pos + 1];
          final b2 = bytes[pos + 2];
          final b3 = bytes[pos + 3];
          if ((b1 & 0xC0) != 0x80 ||
              (b2 & 0xC0) != 0x80 ||
              (b3 & 0xC0) != 0x80) {
            _failAt('Invalid UTF-8 continuation', pos + 1);
          }
          if ((b == 0xF0 && b1 < 0x90) || (b == 0xF4 && b1 >= 0x90)) {
            _failAt('Invalid UTF-8 sequence', pos);
          }
          if (!isWide) {
            s16 = _promoteToWide(s8, out, out + 64);
            isWide = true;
          } else if (out + 2 > s16.length) {
            s16 = _ensureScratch16(out + 64);
          }
          final cp = (((b & 0x07) << 18) |
                  ((b1 & 0x3F) << 12) |
                  ((b2 & 0x3F) << 6) |
                  (b3 & 0x3F)) -
              0x10000;
          s16[out++] = 0xD800 | (cp >> 10);
          s16[out++] = 0xDC00 | (cp & 0x3FF);
          pos += 4;
        } else {
          _failAt('Invalid UTF-8 lead byte', pos);
        }
        continue;
      }
      _failAt('Unescaped control character in string', pos);
    }
    _failAt('Unterminated string', pos);
  }

  num _parseNumber() {
    final bytes = _bytes;
    final len = _len;
    final start = _pos;
    var pos = start;
    if (pos >= len) _fail('Expected number');

    var negative = false;
    if (bytes[pos] == 0x2D) {
      negative = true;
      pos++;
      if (pos >= len) _failAt('Invalid number', pos);
    }

    final first = bytes[pos];
    var mantissa = 0;
    var sigDigits = 0;
    var exp10 = 0;
    var truncated = false;

    if (first == 0x30) {
      pos++;
      if (pos < len && (bytes[pos] ^ 0x30) <= 9) {
        _failAt('Leading zero in number', pos);
      }
    } else if (first >= 0x31 && first <= 0x39) {
      mantissa = first - 0x30;
      pos++;
      final intStart = pos;
      final limit = intStart + (_maxInlineIntDigits - 1);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = bytes[pos] ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      sigDigits = 1 + (pos - intStart);
      if (pos == fastEnd) {
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          exp10++;
          if (d != 0) truncated = true;
          pos++;
        }
      }
    } else {
      _failAt('Expected digit in number', pos);
    }

    var isDouble = false;
    if (pos < len && bytes[pos] == 0x2E) {
      isDouble = true;
      pos++;
      if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
        _failAt('Expected digit after decimal point', pos);
      }
      if (mantissa == 0) {
        while (pos < len && bytes[pos] == 0x30) {
          exp10--;
          pos++;
        }
      }
      final fracStart = pos;
      final limit = fracStart + (_maxInlineIntDigits - sigDigits);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = bytes[pos] ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      final added = pos - fracStart;
      sigDigits += added;
      exp10 -= added;
      if (pos == fastEnd) {
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          if (d != 0) truncated = true;
          pos++;
        }
      }
    }

    if (pos < len) {
      final e = bytes[pos];
      if (e == 0x65 || e == 0x45) {
        isDouble = true;
        pos++;
        var expNeg = false;
        if (pos < len) {
          final sign = bytes[pos];
          if (sign == 0x2D) {
            expNeg = true;
            pos++;
          } else if (sign == 0x2B) {
            pos++;
          }
        }
        if (pos >= len || (bytes[pos] ^ 0x30) > 9) {
          _failAt('Expected digit in exponent', pos);
        }
        var expVal = 0;
        while (pos < len) {
          final d = bytes[pos] ^ 0x30;
          if (d > 9) break;
          if (expVal < 10000) expVal = expVal * 10 + d;
          pos++;
        }
        exp10 += expNeg ? -expVal : expVal;
      }
    }

    _pos = pos;
    if (!isDouble) {
      if (exp10 == 0 && !truncated) return negative ? -mantissa : mantissa;
      final slice = String.fromCharCodes(bytes, start, pos);
      return int.tryParse(slice) ?? double.parse(slice);
    }
    if (mantissa == 0) return negative ? -0.0 : 0.0;
    if (!truncated) {
      if (mantissa <= _maxClingerMantissa && exp10 >= -22 && exp10 <= 22) {
        final double val = exp10 >= 0
            ? mantissa.toDouble() * pow10Table[exp10]
            : mantissa.toDouble() / pow10Table[-exp10];
        return negative ? -val : val;
      }
      final fast = parseFloatEiselLemire(mantissa, exp10, negative, _floatBits);
      if (fast != null) return fast;
    }
    return double.parse(String.fromCharCodes(bytes, start, pos));
  }

  Uint8List _ensureScratch8(int needed) {
    var s = _scratch8;
    if (needed <= s.length) return s;
    var cap = s.length;
    while (cap < needed) {
      cap <<= 1;
    }
    final next = Uint8List(cap);
    next.setRange(0, s.length, s);
    _scratch8 = next;
    return next;
  }

  Uint16List _ensureScratch16(int needed) {
    var s = _scratch16;
    if (needed <= s.length) return s;
    var cap = s.length;
    while (cap < needed) {
      cap <<= 1;
    }
    final next = Uint16List(cap);
    next.setRange(0, s.length, s);
    _scratch16 = next;
    return next;
  }

  Uint16List _promoteToWide(Uint8List s8, int length, int needed) {
    final s16 = _ensureScratch16(needed);
    for (var i = 0; i < length; i++) {
      s16[i] = s8[i];
    }
    return s16;
  }

  Never _fail(String message) => throw FormatException(message, null, _pos);

  Never _failAt(String message, int offset) =>
      throw FormatException(message, null, offset);
}
