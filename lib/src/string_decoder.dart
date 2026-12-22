import 'dart:typed_data';

import 'platform_stub.dart' if (dart.library.io) 'platform_vm.dart';
import 'tables.dart';

const int _maxInlineIntDigits = identical(0, 0.0) ? 15 : 18;
const int _maxClingerMantissa = 9007199254740991;

/// Monomorphic strict RFC 8259 JSON decoder operating directly on Dart [String].
final class StringJsonDecoder {
  StringJsonDecoder({this.maxDepth = 512});

  final int maxDepth;

  String _src = '';
  int _pos = 0;
  int _len = 0;
  Uint8List _scratch8 = Uint8List(256);
  Uint16List _scratch16 = Uint16List(256);
  final StringBuffer _buf = StringBuffer();
  final ByteData _floatBits = ByteData(8);
  final StringKeyCache _keyCache = StringKeyCache();

  Object? decode(String source) {
    _src = source;
    _pos = 0;
    _len = source.length;
    try {
      if (_pos < _len && source.codeUnitAt(_pos) <= 0x20) _skipWhitespace();
      if (_pos >= _len) _fail('Unexpected end of input');
      final result = _parseValue(0);
      if (_pos < _len && source.codeUnitAt(_pos) <= 0x20) _skipWhitespace();
      if (_pos != _len) _fail('Unexpected trailing character');
      return result;
    } finally {
      _src = '';
    }
  }

  @pragma('vm:prefer-inline')
  void _skipWhitespace() {
    final src = _src;
    final len = _len;
    var pos = _pos;
    while (pos < len) {
      final c = src.codeUnitAt(pos);
      if (c == 0x20) {
        pos++;
        continue;
      }
      if (c == 0x0A || c == 0x0D || c == 0x09) {
        pos++;
        continue;
      }
      break;
    }
    _pos = pos;
  }

  Object? _parseValue(int depth) {
    final c = _src.codeUnitAt(_pos);
    switch (c) {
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
    final src = _src;
    final len = _len;
    var pos = _pos + 1; // consume '{'
    if (pos >= len) _failAt('Unterminated object', pos);
    var c = src.codeUnitAt(pos);
    if (c <= 0x20) {
      do {
        if (c != 0x20 && c != 0x0A && c != 0x0D && c != 0x09) break;
        pos++;
        if (pos >= len) _failAt('Unterminated object', pos);
        c = src.codeUnitAt(pos);
      } while (c <= 0x20);
    }

    final map = <String, dynamic>{};
    if (c == 0x7D) {
      _pos = pos + 1;
      return map;
    }

    while (true) {
      if (c != 0x22) {
        _failAt('Expected property name string', pos);
      }
      _pos = pos;
      final key = supportsPackedKeyCache ? _parseKey() : _parseString();
      pos = _pos;

      if (pos >= len) _failAt('Expected ":" after property name', pos);
      c = src.codeUnitAt(pos);
      if (c != 0x3A) {
        while (c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09) {
          pos++;
          if (pos >= len) _failAt('Expected ":" after property name', pos);
          c = src.codeUnitAt(pos);
        }
        if (c != 0x3A) _failAt('Expected ":" after property name', pos);
      }
      pos++; // consume ':'

      if (pos >= len) _failAt('Expected value after ":"', pos);
      var vc = src.codeUnitAt(pos);
      if (vc <= 0x20) {
        if (vc == 0x20) {
          pos++;
          if (pos >= len) _failAt('Expected value after ":"', pos);
          vc = src.codeUnitAt(pos);
        }
        while (vc == 0x20 || vc == 0x0A || vc == 0x0D || vc == 0x09) {
          pos++;
          if (pos >= len) _failAt('Expected value after ":"', pos);
          vc = src.codeUnitAt(pos);
        }
      }

      final Object? value;
      if (vc == 0x22) {
        _pos = pos;
        value = _parseString();
        pos = _pos;
      } else if (vc >= 0x31 && vc <= 0x39) {
        var v = vc - 0x30;
        var p = pos + 1;
        final fastEnd = pos + 15 < len ? pos + 15 : len;
        while (p < fastEnd) {
          final d = src.codeUnitAt(p) ^ 0x30;
          if (d > 9) break;
          v = v * 10 + d;
          p++;
        }
        if (p < len) {
          final nc = src.codeUnitAt(p);
          if (nc == 0x2C || nc == 0x7D || nc == 0x20 || nc == 0x0A || nc == 0x0D || nc == 0x09) {
            value = v;
            pos = p;
          } else if (nc == 0x2E && p - pos <= 14 && p + 1 < len) {
            var fp = p + 1;
            final d0 = src.codeUnitAt(fp) ^ 0x30;
            if (d0 <= 9) {
              v = v * 10 + d0;
              fp++;
              final fracEnd = pos + 16 < len ? pos + 16 : len;
              while (fp < fracEnd) {
                final d = src.codeUnitAt(fp) ^ 0x30;
                if (d > 9) break;
                v = v * 10 + d;
                fp++;
              }
              if (fp >= len) {
                value = v.toDouble() / pow10Table[fp - p - 1];
                pos = fp;
              } else {
                final tc = src.codeUnitAt(fp);
                if (tc == 0x2C || tc == 0x7D || tc == 0x20 || tc == 0x0A || tc == 0x0D || tc == 0x09) {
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
      } else if (vc == 0x30 &&
          pos + 1 < len &&
          (src.codeUnitAt(pos + 1) == 0x2C ||
              src.codeUnitAt(pos + 1) == 0x7D ||
              src.codeUnitAt(pos + 1) == 0x20 ||
              src.codeUnitAt(pos + 1) == 0x0A ||
              src.codeUnitAt(pos + 1) == 0x0D ||
              src.codeUnitAt(pos + 1) == 0x09)) {
        value = 0;
        pos++;
      } else if (vc == 0x74 &&
          pos + 4 <= len &&
          src.codeUnitAt(pos + 1) == 0x72 &&
          src.codeUnitAt(pos + 2) == 0x75 &&
          src.codeUnitAt(pos + 3) == 0x65) {
        value = true;
        pos += 4;
      } else if (vc == 0x66 &&
          pos + 5 <= len &&
          src.codeUnitAt(pos + 1) == 0x61 &&
          src.codeUnitAt(pos + 2) == 0x6C &&
          src.codeUnitAt(pos + 3) == 0x73 &&
          src.codeUnitAt(pos + 4) == 0x65) {
        value = false;
        pos += 5;
      } else if (vc == 0x6E &&
          pos + 4 <= len &&
          src.codeUnitAt(pos + 1) == 0x75 &&
          src.codeUnitAt(pos + 2) == 0x6C &&
          src.codeUnitAt(pos + 3) == 0x6C) {
        value = null;
        pos += 4;
      } else if (vc == 0x7B) {
        _pos = pos;
        value = _parseObject(nextDepth);
        pos = _pos;
      } else if (vc == 0x5B) {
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
      var sep = src.codeUnitAt(pos);
      if (sep <= 0x20) {
        do {
          if (sep != 0x20 && sep != 0x0A && sep != 0x0D && sep != 0x09) break;
          pos++;
          if (pos >= len) _failAt('Unterminated object', pos);
          sep = src.codeUnitAt(pos);
        } while (sep <= 0x20);
      }

      if (sep == 0x2C) {
        pos++;
        if (pos >= len) _failAt('Unterminated object', pos);
        c = src.codeUnitAt(pos);
        if (c <= 0x20) {
          if (c == 0x0A) {
            pos++;
            if (pos >= len) _failAt('Unterminated object', pos);
            c = src.codeUnitAt(pos);
          }
          while (c == 0x20) {
            pos++;
            if (pos >= len) _failAt('Unterminated object', pos);
            c = src.codeUnitAt(pos);
          }
          while (c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09) {
            pos++;
            if (pos >= len) _failAt('Unterminated object', pos);
            c = src.codeUnitAt(pos);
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
    final src = _src;
    final len = _len;
    var pos = _pos + 1; // consume '['
    if (pos >= len) _failAt('Unterminated array', pos);
    var c = src.codeUnitAt(pos);
    if (c <= 0x20) {
      do {
        if (c != 0x20 && c != 0x0A && c != 0x0D && c != 0x09) break;
        pos++;
        if (pos >= len) _failAt('Unterminated array', pos);
        c = src.codeUnitAt(pos);
      } while (c <= 0x20);
    }

    final list = <dynamic>[];
    if (c == 0x5D) {
      _pos = pos + 1;
      return list;
    }

    while (true) {
      final Object? item;
      if (c == 0x7B) {
        _pos = pos;
        item = _parseObject(nextDepth);
        pos = _pos;
      } else if (c == 0x22) {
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
      var sep = src.codeUnitAt(pos);
      if (sep <= 0x20) {
        do {
          if (sep != 0x20 && sep != 0x0A && sep != 0x0D && sep != 0x09) break;
          pos++;
          if (pos >= len) _failAt('Unterminated array', pos);
          sep = src.codeUnitAt(pos);
        } while (sep <= 0x20);
      }

      if (sep == 0x2C) {
        pos++;
        if (pos >= len) _failAt('Unterminated array', pos);
        c = src.codeUnitAt(pos);
        if (c <= 0x20) {
          if (c == 0x0A) {
            pos++;
            if (pos >= len) _failAt('Unterminated array', pos);
            c = src.codeUnitAt(pos);
          }
          while (c == 0x20) {
            pos++;
            if (pos >= len) _failAt('Unterminated array', pos);
            c = src.codeUnitAt(pos);
          }
          while (c == 0x20 || c == 0x0A || c == 0x0D || c == 0x09) {
            pos++;
            if (pos >= len) _failAt('Unterminated array', pos);
            c = src.codeUnitAt(pos);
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
    final src = _src;
    if (pos + 4 <= _len &&
        src.codeUnitAt(pos + 1) == 0x72 &&
        src.codeUnitAt(pos + 2) == 0x75 &&
        src.codeUnitAt(pos + 3) == 0x65) {
      _pos = pos + 4;
      return true;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  bool _parseFalse() {
    final pos = _pos;
    final src = _src;
    if (pos + 5 <= _len &&
        src.codeUnitAt(pos + 1) == 0x61 &&
        src.codeUnitAt(pos + 2) == 0x6C &&
        src.codeUnitAt(pos + 3) == 0x73 &&
        src.codeUnitAt(pos + 4) == 0x65) {
      _pos = pos + 5;
      return false;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  Null _parseNull() {
    final pos = _pos;
    final src = _src;
    if (pos + 4 <= _len &&
        src.codeUnitAt(pos + 1) == 0x75 &&
        src.codeUnitAt(pos + 2) == 0x6C &&
        src.codeUnitAt(pos + 3) == 0x6C) {
      _pos = pos + 4;
      return null;
    }
    _fail('Invalid literal');
  }

  @pragma('vm:prefer-inline')
  String _parseKey() => _parseCachedString(_keyCache);

  @pragma('vm:prefer-inline')
  String _parseString() => _parseStringFrom(_pos + 1, _pos + 1);

  String _parseCachedString(StringKeyCache cache) {
    final src = _src;
    final len = _len;
    final start = _pos + 1;
    var pos = start;

    // Pack first 1..8 ASCII code units at 7 bits each (max 56 bits -> always Smi).
    final end1 = start + 8 < len ? start + 8 : len;
    var w1 = 0;
    while (pos < end1) {
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        _pos = pos + 1;
        final keyLen = pos - start;
        if (keyLen == 0) return '';
        return cache.lookupOrInsert1(w1, keyLen, src, start, pos);
      }
      if (c >= 128) return _parseStringFrom(start, pos + 1);
      if (c == 0x5C || c < 0x20) return _parseStringSlow(start, pos);
      w1 = (w1 << 7) | c;
      pos++;
    }

    if (pos < len && src.codeUnitAt(pos) == 0x22) {
      _pos = pos + 1;
      return cache.lookupOrInsert1(w1, 8, src, start, pos);
    }

    // Pack chars 9..16 at 7 bits each (max 56 bits -> always Smi).
    final end2 = start + 16 < len ? start + 16 : len;
    var w2 = 0;
    while (pos < end2) {
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        _pos = pos + 1;
        return cache.lookupOrInsert2(w1, w2, pos - start, src, start, pos);
      }
      if (c >= 128) return _parseStringFrom(start, pos + 1);
      if (c == 0x5C || c < 0x20) return _parseStringSlow(start, pos);
      w2 = (w2 << 7) | c;
      pos++;
    }

    if (pos < len && src.codeUnitAt(pos) == 0x22) {
      _pos = pos + 1;
      return cache.lookupOrInsert2(w1, w2, 16, src, start, pos);
    }

    // Scan remaining chars of 17+ char keys with zero LUT loads.
    while (pos < len) {
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        _pos = pos + 1;
        final keyLen = pos - start;
        if (keyLen <= 40) {
          return cache.lookupOrInsertLong(w1, w2, keyLen, src, start, pos);
        }
        return src.substring(start, pos);
      }
      if (c == 0x5C || c < 0x20) return _parseStringSlow(start, pos);
      pos++;
    }
    _failAt('Unterminated string', pos);
  }

  String _parseStringFrom(int start, int pos) {
    final src = _src;
    final len = _len;
    final end2 = len - 2;
    while (pos <= end2) {
      final c0 = src.codeUnitAt(pos);
      if (c0 == 0x22) {
        _pos = pos + 1;
        return pos == start ? '' : src.substring(start, pos);
      }
      if (c0 == 0x5C || c0 < 0x20) return _parseStringSlow(start, pos);
      final c1 = src.codeUnitAt(pos + 1);
      if (c1 == 0x22) {
        _pos = pos + 2;
        return src.substring(start, pos + 1);
      }
      if (c1 == 0x5C || c1 < 0x20) return _parseStringSlow(start, pos + 1);
      pos += 2;
    }
    while (pos < len) {
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        _pos = pos + 1;
        return pos == start ? '' : src.substring(start, pos);
      }
      if (c == 0x5C || c < 0x20) return _parseStringSlow(start, pos);
      pos++;
    }
    _failAt('Unterminated string', pos);
  }

  String _parseStringSlow(int start, int pos) {
    // For long strings with sparse escapes (e.g. multi-KB Markdown/HTML text),
    // chunked StringBuffer writes copy unescaped runs via native VM memcpy
    // instead of copying char-by-char into scratch.
    if (pos - start >= 64) {
      return _parseStringSlowChunked(start, pos);
    }

    final src = _src;
    final len = _len;

    // Stay in 1-byte Uint8List scratch while all code units <= 0xFF so
    // String.fromCharCodes allocates a OneByteString directly.
    var isWide = false;
    final prefixLen = pos - start;
    var s8 = _ensureScratch8(prefixLen + 32);
    var s16 = _scratch16;
    var out = 0;

    if (prefixLen > 0) {
      for (var i = start; i < pos; i++) {
        final ch = src.codeUnitAt(i);
        if (ch <= 0xFF) {
          s8[out++] = ch;
        } else {
          s16 = _promoteToWide(s8, out, prefixLen + 64);
          isWide = true;
          for (; i < pos; i++) {
            s16[out++] = src.codeUnitAt(i);
          }
          break;
        }
      }
    }

    while (pos < len) {
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        _pos = pos + 1;
        return isWide
            ? String.fromCharCodes(s16, 0, out)
            : String.fromCharCodes(s8, 0, out);
      }

      if (c == 0x5C) {
        pos++;
        if (pos >= len) _failAt('Unterminated escape sequence', pos);
        final esc = src.codeUnitAt(pos++);
        final mapped = esc < 256 ? escapeLut[esc] : 0;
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
          final c0 = src.codeUnitAt(pos);
          final c1 = src.codeUnitAt(pos + 1);
          final c2 = src.codeUnitAt(pos + 2);
          final c3 = src.codeUnitAt(pos + 3);
          if ((c0 | c1 | c2 | c3) >= 256) {
            _failAt('Invalid hex digit in unicode escape', pos);
          }
          final unit = (hexLut[c0] << 12) |
              (hexLut[c1] << 8) |
              (hexLut[c2] << 4) |
              hexLut[c3];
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

      if (c < 0x20) {
        _failAt('Unescaped control character in string', pos);
      }

      // Scan full unescaped run first, then grow scratch once and copy tightly.
      final runStart = pos;
      pos++;
      while (pos < len) {
        final ch = src.codeUnitAt(pos);
        if (ch == 0x22 || ch == 0x5C || ch < 0x20) break;
        pos++;
      }
      final runLen = pos - runStart;
      // If a long unescaped run appears (e.g. multi-KB Markdown), hand off to
      // chunked StringBuffer so remaining runs copy via native VM substring memcpy.
      if (runLen >= 128) {
        final buf = _buf..clear();
        if (out > 0) {
          buf.write(isWide
              ? String.fromCharCodes(s16, 0, out)
              : String.fromCharCodes(s8, 0, out));
        }
        buf.write(src.substring(runStart, pos));
        return _parseStringSlowChunkedContinue(pos);
      }
      if (!isWide) {
        if (out + runLen > s8.length) {
          s8 = _ensureScratch8(out + runLen + 64);
        }
        for (var i = runStart; i < pos; i++) {
          final ch = src.codeUnitAt(i);
          if (ch <= 0xFF) {
            s8[out++] = ch;
          } else {
            s16 = _promoteToWide(s8, out, out + (pos - i) + 64);
            isWide = true;
            for (; i < pos; i++) {
              s16[out++] = src.codeUnitAt(i);
            }
            break;
          }
        }
      } else {
        if (out + runLen > s16.length) {
          s16 = _ensureScratch16(out + runLen + 64);
        }
        for (var i = runStart; i < pos; i++) {
          s16[out++] = src.codeUnitAt(i);
        }
      }
    }
    _failAt('Unterminated string', pos);
  }

  String _parseStringSlowChunked(int start, int pos) {
    final buf = _buf..clear();
    if (pos > start) buf.write(_src.substring(start, pos));
    return _parseStringSlowChunkedContinue(pos);
  }

  String _parseStringSlowChunkedContinue(int pos) {
    final src = _src;
    final len = _len;
    final buf = _buf;
    var chunkStart = pos;

    while (pos < len) {
      final c = src.codeUnitAt(pos);
      if (c != 0x22 && c != 0x5C && c >= 0x20) {
        pos++;
        continue;
      }
      if (c == 0x22) {
        if (pos > chunkStart) buf.write(src.substring(chunkStart, pos));
        _pos = pos + 1;
        final result = buf.toString();
        buf.clear();
        return result;
      }
      if (c == 0x5C) {
        if (pos > chunkStart) buf.write(src.substring(chunkStart, pos));
        pos++;
        if (pos >= len) _failAt('Unterminated escape sequence', pos);
        final esc = src.codeUnitAt(pos++);
        final mapped = esc < 256 ? escapeLut[esc] : 0;
        if (mapped != 0) {
          buf.writeCharCode(mapped);
        } else if (esc == 0x75) {
          if (pos + 4 > len) _failAt('Truncated unicode escape', pos);
          final c0 = src.codeUnitAt(pos);
          final c1 = src.codeUnitAt(pos + 1);
          final c2 = src.codeUnitAt(pos + 2);
          final c3 = src.codeUnitAt(pos + 3);
          if ((c0 | c1 | c2 | c3) >= 256) {
            _failAt('Invalid hex digit in unicode escape', pos);
          }
          final unit = (hexLut[c0] << 12) |
              (hexLut[c1] << 8) |
              (hexLut[c2] << 4) |
              hexLut[c3];
          if (unit < 0) _failAt('Invalid hex digit in unicode escape', pos);
          pos += 4;
          buf.writeCharCode(unit);
        } else {
          _failAt('Invalid escape character', pos - 1);
        }
        chunkStart = pos;
        continue;
      }
      _failAt('Unescaped control character in string', pos);
    }
    _failAt('Unterminated string', pos);
  }

  num _parseNumber() {
    final src = _src;
    final len = _len;
    final start = _pos;
    var pos = start;
    var negative = false;

    if (src.codeUnitAt(pos) == 0x2D) {
      negative = true;
      pos++;
      if (pos >= len) _failAt('Invalid number', pos);
    }

    final first = src.codeUnitAt(pos);
    var mantissa = 0;
    var sigDigits = 0;
    var exp10 = 0;
    var truncated = false;

    if (first == 0x30) {
      pos++;
      if (pos < len && (src.codeUnitAt(pos) ^ 0x30) <= 9) {
        _failAt('Leading zero in number', pos);
      }
    } else if (first >= 0x31 && first <= 0x39) {
      mantissa = first - 0x30;
      pos++;
      final intStart = pos;
      final limit = intStart + (_maxInlineIntDigits - 1);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = src.codeUnitAt(pos) ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      sigDigits = 1 + (pos - intStart);
      if (pos == fastEnd) {
        while (pos < len) {
          final d = src.codeUnitAt(pos) ^ 0x30;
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
    if (pos < len && src.codeUnitAt(pos) == 0x2E) {
      isDouble = true;
      pos++;
      if (pos >= len || (src.codeUnitAt(pos) ^ 0x30) > 9) {
        _failAt('Expected digit after decimal point', pos);
      }
      if (mantissa == 0) {
        while (pos < len && src.codeUnitAt(pos) == 0x30) {
          exp10--;
          pos++;
        }
      }
      final fracStart = pos;
      final limit = fracStart + (_maxInlineIntDigits - sigDigits);
      final fastEnd = limit < len ? limit : len;
      while (pos < fastEnd) {
        final d = src.codeUnitAt(pos) ^ 0x30;
        if (d > 9) break;
        mantissa = mantissa * 10 + d;
        pos++;
      }
      final added = pos - fracStart;
      sigDigits += added;
      exp10 -= added;
      if (pos == fastEnd) {
        while (pos < len) {
          final d = src.codeUnitAt(pos) ^ 0x30;
          if (d > 9) break;
          if (d != 0) truncated = true;
          pos++;
        }
      }
    }

    if (pos < len) {
      final e = src.codeUnitAt(pos);
      if (e == 0x65 || e == 0x45) {
        isDouble = true;
        pos++;
        var expNeg = false;
        if (pos < len) {
          final sign = src.codeUnitAt(pos);
          if (sign == 0x2D) {
            expNeg = true;
            pos++;
          } else if (sign == 0x2B) {
            pos++;
          }
        }
        if (pos >= len || (src.codeUnitAt(pos) ^ 0x30) > 9) {
          _failAt('Expected digit in exponent', pos);
        }
        var expVal = 0;
        while (pos < len) {
          final d = src.codeUnitAt(pos) ^ 0x30;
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
      final slice = src.substring(start, pos);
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
    return double.parse(src.substring(start, pos));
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

  Never _fail(String message) => throw FormatException(message, _src, _pos);

  Never _failAt(String message, int offset) =>
      throw FormatException(message, _src, offset);
}
