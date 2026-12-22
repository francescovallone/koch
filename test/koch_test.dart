import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:koch/koch.dart';
import 'package:test/test.dart';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

final _stdFused = utf8.decoder.fuse(json.decoder);

void _expectParity(String input) {
  final raw = _bytes(input);
  final expected = _stdFused.convert(raw);

  final actualBytes = kochDecodeBytes(raw);
  expect(actualBytes, equals(expected), reason: 'Bytes input: $input');
  expect(actualBytes.runtimeType, equals(expected.runtimeType),
      reason: 'Bytes type mismatch for input: $input');
  if (expected is double && actualBytes is double) {
    expect(actualBytes.isNegative, equals(expected.isNegative),
        reason: 'Bytes sign mismatch for input: $input');
  }

  final actualStr = kochDecode(input);
  expect(actualStr, equals(expected), reason: 'String input: $input');
  expect(actualStr.runtimeType, equals(expected.runtimeType),
      reason: 'String type mismatch for input: $input');
  if (expected is double && actualStr is double) {
    expect(actualStr.isNegative, equals(expected.isNegative),
        reason: 'String sign mismatch for input: $input');
  }
}

void main() {
  group('Primitives & parity with dart:convert', () {
    test('literals and whitespace', () {
      for (final s in [
        'true',
        'false',
        'null',
        ' \t\r\n true \n\r\t ',
        '{}',
        '[]',
        ' { } ',
        ' [ ] ',
      ]) {
        _expectParity(s);
      }
    });

    test('numbers including int64 boundaries, -0, floats, exponents', () {
      for (final s in [
        '0',
        '-0',
        '0.0',
        '-0.0',
        '1',
        '-1',
        '42',
        '-9876543210',
        '999999999999999999', // 18 digits
        '-999999999999999999',
        '9223372036854775807', // int64 max (19 digits)
        '-9223372036854775808', // int64 min (19 digits)
        '9223372036854775808', // int64 overflow -> double
        '-9223372036854775809', // int64 underflow -> double
        '123456789012345678901234567890',
        '0.123456789',
        '0.005',
        '0.000',
        '-0.000',
        '0.000000000000000123',
        '-65.613616999999977',
        '43.420273000000009',
        '9007199254740991.0',
        '9007199254740992.0',
        '9007199254740993.0',
        '1.0000000000000002',
        '0.1',
        '0.2',
        '0.3',
        '-140.123456',
        '1e0',
        '1E0',
        '1e+10',
        '1e-10',
        '1e9999999999',
        '1e-9999999999',
        '3.141592653589793',
        '1.7976931348623157e+308',
        '5e-324',
      ]) {
        _expectParity(s);
      }
    });

    test('strings, escapes, unicode, surrogate pairs, DEL', () {
      for (final s in [
        '""',
        '"hello"',
        '"a\\"b\\\\c\\/d\\be\\ff\\ng\\rh\\ti"',
        '"\\u0000\\u001f\\u007f\\u00e9\\u20ac"',
        '"\\uD83D\\uDE80"', // rocket surrogate pair
        '"\\ud834\\udd1e"', // musical symbol G clef
        '"\\uD800"', // lone surrogate escape (matches dart:convert)
        '"Café € 🚀 日本語 Привет"',
        '"prefix \x7f suffix"', // 0x7F is allowed unescaped in RFC 8259
        '"${'a' * 1000}\\n${'b' * 1000}"', // triggers scratch buffer growth
      ]) {
        _expectParity(s);
      }
    });

    test('nested objects, arrays, duplicate keys', () {
      _expectParity('{"a":1,"b":[true,false,null,"x",{"nested":[-1,2.5]}]}');
      _expectParity('{"dup":1,"dup":2}');
    });

    test('SWAR boundaries: key lengths 0..45 and mixed whitespace >=256B', () {
      // Pad payload > 256 bytes so SWAR64 ByteData path is active.
      final entries = <String>[];
      for (final len in [0, 1, 2, 7, 8, 9, 15, 16, 17, 24, 39, 40, 41, 45]) {
        final key = 'k' * len;
        entries.add('\r\n\t   "$key"  \t\r\n : $len');
      }
      final json = '{\n${entries.join(',\n')},\n"pad":"${'x' * 260}"\n}  \t\r\n';
      _expectParity(json);
      // Verify illegal whitespace right after space is still rejected in SWAR mode.
      expect(
        () => kochDecodeBytes(_bytes('${' ' * 260} \x0b{}')),
        throwsFormatException,
      );
      expect(
        () => kochDecodeBytes(_bytes('${' ' * 260} !{}')),
        throwsFormatException,
      );
    });
  });

  group('Strict RFC 8259 rejection tests', () {
    final invalidStrings = <String>[
      '',
      '   \t\r\n  ',
      'true false',
      '123 456',
      '{} []',
      'True',
      'FALSE',
      'NULL',
      'NaN',
      'Infinity',
      '-Infinity',
      'undefined',
      'tru',
      'fals',
      'nul',
      // Illegal whitespace (VT, FF, NBSP, BOM)
      '\x0b1',
      '\x0c1',
      '\uFEFF1',
      // Trailing/leading/double commas
      '[1,]',
      '[,1]',
      '[1,,2]',
      '{"a":1,}',
      '{,"a":1}',
      '{"a":1,,"b":2}',
      // Missing colon / unquoted keys / single quotes
      '{a:1}',
      "{'a':1}",
      '{"a" 1}',
      '{"a":}',
      '{"a":1',
      '[1,2',
      // Numbers
      '+1',
      '01',
      '-01',
      '00',
      '.5',
      '-.5',
      '1.',
      '1.e5',
      '1e',
      '1e+',
      '1e-',
      '-',
      '--1',
      // Strings & escapes
      '"unterminated',
      '"bad\\escape"',
      '"\\a"',
      '"\\x20"',
      '"\\\'"',
      '"\\u123"',
      '"\\u123g"',
      '"\\uZZZZ"',
      '"raw\nnewline"',
      '"raw\ttab"',
      '"raw\x00null"',
      '"raw\x1fctrl"',
    ];

    for (final bad in invalidStrings) {
      test('rejects ${jsonEncode(bad)}', () {
        expect(() => kochDecodeBytes(_bytes(bad)), throwsFormatException);
        expect(() => kochDecode(bad), throwsFormatException);
      });
    }
  });

  group('Strict UTF-8 validation tests', () {
    final invalidByteSequences = <String, List<int>>{
      'lone continuation byte': [0x22, 0x80, 0x22],
      'overlong 2-byte C0 AF': [0x22, 0xC0, 0xAF, 0x22],
      'overlong 2-byte C1 BF': [0x22, 0xC1, 0xBF, 0x22],
      'truncated 2-byte': [0x22, 0xC2, 0x22],
      'overlong 3-byte E0 80 AF': [0x22, 0xE0, 0x80, 0xAF, 0x22],
      'overlong 3-byte E0 9F BF': [0x22, 0xE0, 0x9F, 0xBF, 0x22],
      'UTF-8 encoded surrogate U+D800 (ED A0 80)': [
        0x22,
        0xED,
        0xA0,
        0x80,
        0x22,
      ],
      'UTF-8 encoded surrogate U+DFFF (ED BF BF)': [
        0x22,
        0xED,
        0xBF,
        0xBF,
        0x22,
      ],
      'truncated 3-byte': [0x22, 0xE2, 0x82, 0x22],
      'overlong 4-byte F0 80 80 AF': [0x22, 0xF0, 0x80, 0x80, 0xAF, 0x22],
      'above U+10FFFF (F4 90 80 80)': [0x22, 0xF4, 0x90, 0x80, 0x80, 0x22],
      'invalid lead byte F5': [0x22, 0xF5, 0x80, 0x80, 0x80, 0x22],
      'invalid byte FF': [0x22, 0xFF, 0x22],
      'truncated 4-byte': [0x22, 0xF0, 0x9F, 0x9A, 0x22],
      'UTF-8 BOM before value': [0xEF, 0xBB, 0xBF, 0x7B, 0x7D],
    };

    for (final entry in invalidByteSequences.entries) {
      test('rejects ${entry.key}', () {
        expect(
          () => kochDecodeBytes(Uint8List.fromList(entry.value)),
          throwsFormatException,
        );
      });
    }
  });

  group('Depth limit & decoder reuse', () {
    test('enforces maxDepth for arrays and objects', () {
      final decoder = KochDecoder(maxDepth: 8);
      final okStr = '${'[' * 8}${']' * 8}';
      final tooDeepStr = '${'[' * 9}${']' * 9}';
      expect(decoder.decodeBytes(_bytes(okStr)), isA<List<dynamic>>());
      expect(() => decoder.decodeBytes(_bytes(tooDeepStr)), throwsFormatException);
      expect(decoder.decodeString(okStr), isA<List<dynamic>>());
      expect(() => decoder.decodeString(tooDeepStr), throwsFormatException);

      // Decoder stays clean and usable after throwing.
      expect(decoder.decodeBytes(_bytes('{"ok":true}')), {'ok': true});
      expect(decoder.decodeString('{"ok":true}'), {'ok': true});
    });
  });

  group('KochReader On-Demand cursor', () {
    test('reads typed values, nested structures, and skips unused fields', () {
      final payload = _bytes(
        '{"skip_obj":{"a":[1,2.5,true,null,"hi\\n\\u20ac🚀"]},'
        '"id":42,"score":98.5,"active":true,"nothing":null,'
        '"tags":["fast","strict"],"dynamic":{"x":1}}',
      );
      final reader = KochReader(payload);
      expect(reader.peek(), JsonToken.objectStart);

      int? id;
      double? score;
      bool? active;
      var sawNull = false;
      final tags = <String>[];
      Object? dyn;

      reader.beginObject();
      for (String? key; (key = reader.nextKey()) != null;) {
        switch (key) {
          case 'id':
            expect(reader.peek(), JsonToken.number);
            id = reader.readInt();
          case 'score':
            score = reader.readDouble();
          case 'active':
            expect(reader.peek(), JsonToken.boolean);
            active = reader.readBool();
          case 'nothing':
            expect(reader.peek(), JsonToken.nullValue);
            reader.readNull();
            sawNull = true;
          case 'tags':
            expect(reader.peek(), JsonToken.arrayStart);
            reader.beginArray();
            while (reader.nextElement()) {
              tags.add(reader.readString());
            }
          case 'dynamic':
            dyn = reader.readValue();
          default:
            reader.skipValue();
        }
      }
      reader.expectEnd();

      expect(id, 42);
      expect(score, 98.5);
      expect(active, isTrue);
      expect(sawNull, isTrue);
      expect(tags, ['fast', 'strict']);
      expect(dyn, {'x': 1});

      // Reusable via reset()
      reader.reset(_bytes('[10, 20, 30]'));
      var sum = 0;
      reader.beginArray();
      while (reader.nextElement()) {
        sum += reader.readInt();
      }
      reader.expectEnd();
      expect(sum, 60);
    });

    test('readInt rejects floats and overflow', () {
      expect(() => KochReader(_bytes('1.5')).readInt(), throwsFormatException);
      expect(() => KochReader(_bytes('1e2')).readInt(), throwsFormatException);
      expect(
        () => KochReader(_bytes('9223372036854775808')).readInt(),
        throwsFormatException,
      );
      expect(KochReader(_bytes('9223372036854775807')).readInt(),
          9223372036854775807);
      expect(KochReader(_bytes('-9223372036854775808')).readInt(),
          -9223372036854775808);
    });

    test('skipValue enforces strict RFC 8259 and UTF-8 validation', () {
      final invalidSkipped = <List<int>>[
        utf8.encode('{"skip":[1,]}'),
        utf8.encode('{"skip":{"a":01}}'),
        utf8.encode('{"skip":"bad\\escape"}'),
        utf8.encode('{"skip":"raw\nnewline"}'),
        // Invalid UTF-8 surrogate inside skipped string
        [...utf8.encode('{"skip":"'), 0xED, 0xA0, 0x80, ...utf8.encode('"}')],
      ];
      for (final raw in invalidSkipped) {
        expect(() {
          final r = KochReader(Uint8List.fromList(raw));
          r.beginObject();
          while (r.nextKey() != null) {
            r.skipValue();
          }
          r.expectEnd();
        }, throwsFormatException);
      }
    });

    test('On-Demand extraction matches dart:convert on canada.json', () {
      final file = File('benchmark/data/canada.json');
      if (!file.existsSync()) return;
      final bytes = file.readAsBytesSync();

      // Reference sum via dart:convert
      final doc = _stdFused.convert(bytes) as Map<String, dynamic>;
      final features = doc['features'] as List<dynamic>;
      var expectedCount = 0;
      var expectedSum = 0.0;
      for (final f in features) {
        final coords =
            ((f as Map)['geometry'] as Map)['coordinates'] as List<dynamic>;
        for (final poly in coords) {
          for (final pt in poly as List<dynamic>) {
            final pair = pt as List<dynamic>;
            expectedSum += (pair[0] as num).toDouble() + (pair[1] as num).toDouble();
            expectedCount++;
          }
        }
      }

      // Zero-Map extraction via KochReader
      final r = KochReader(bytes);
      var count = 0;
      var sum = 0.0;
      r.beginObject();
      for (String? k; (k = r.nextKey()) != null;) {
        if (k == 'features') {
          r.beginArray();
          while (r.nextElement()) {
            r.beginObject();
            for (String? fk; (fk = r.nextKey()) != null;) {
              if (fk == 'geometry') {
                r.beginObject();
                for (String? gk; (gk = r.nextKey()) != null;) {
                  if (gk == 'coordinates') {
                    r.beginArray();
                    while (r.nextElement()) {
                      r.beginArray();
                      while (r.nextElement()) {
                        r.beginArray();
                        final lon = r.nextElement() ? r.readDouble() : 0.0;
                        final lat = r.nextElement() ? r.readDouble() : 0.0;
                        if (r.nextElement()) fail('Expected 2-element pair');
                        sum += lon + lat;
                        count++;
                      }
                    }
                  } else {
                    r.skipValue();
                  }
                }
              } else {
                r.skipValue();
              }
            }
          }
        } else {
          r.skipValue();
        }
      }
      r.expectEnd();

      expect(count, equals(expectedCount));
      expect(sum, equals(expectedSum));
    });
  });

  group('Interchangeability with dart:convert fused codecs & encoders', () {
    Object? decodeViaConverter(
      List<int> input,
      Converter<List<int>, Object?> decoder,
    ) =>
        decoder.convert(input);

    List<int> encodeViaConverter(
      Object? input,
      Converter<Object?, List<int>> encoder,
    ) =>
        encoder.convert(input);

    Object? roundTripViaCodec(Object? input, Codec<Object?, List<int>> codec) =>
        codec.decode(codec.encode(input));

    test('decoder, encoder, and codec are drop-in interchangeable', () {
      final sample = <String, dynamic>{
        'id': 42,
        'min': -9223372036854775808,
        'max': 9223372036854775807,
        'pi': 3.141592653589793,
        'ok': true,
        'none': null,
        'text': 'Hello "Koch" \n\t\b\f\r\x00\x1f Café € 🚀 日本語',
        'list': [1, 2, 3, -4567890],
      };

      final stdFusedCodec = json.fuse(utf8);
      final stdBytes = encodeViaConverter(sample, json.encoder.fuse(utf8.encoder));
      final kochBytes = encodeViaConverter(sample, koch.encoder);
      expect(kochBytes, equals(stdBytes));

      expect(
        decodeViaConverter(stdBytes, koch.decoder),
        equals(decodeViaConverter(stdBytes, utf8.decoder.fuse(json.decoder))),
      );
      // Also works with plain List<int> (not Uint8List).
      expect(
        decodeViaConverter(List<int>.from(stdBytes), KochDecoder()),
        equals(sample),
      );
      expect(roundTripViaCodec(sample, koch), equals(roundTripViaCodec(sample, stdFusedCodec)));

      // String codec / decoder interchangeability.
      Converter<String, Object?> strDec = kochString.decoder;
      expect(strDec.convert('{"a":1}'), equals(json.decoder.convert('{"a":1}')));
      Codec<Object?, String> strCodec = kochString;
      expect(strCodec.decode(strCodec.encode(sample)), equals(sample));
    });

    test('Stream.transform and Converter.fuse work identically', () async {
      final raw = utf8.encode('{"msg":"Café 🚀","n":[1,2,3]}');
      // Split across arbitrary byte boundaries (including mid-UTF-8 emoji).
      Stream<List<int>> chunked() async* {
        for (var i = 0; i < raw.length; i += 3) {
          yield raw.sublist(i, i + 3 > raw.length ? raw.length : i + 3);
        }
      }

      final fromStd = await chunked().transform(utf8.decoder.fuse(json.decoder)).single;
      final fromKoch = await chunked().transform(koch.decoder).single;
      expect(fromKoch, equals(fromStd));

      final encodedStream = await Stream<Object?>.fromIterable([
        {'a': 1},
        [true, null],
      ]).transform(koch.encoder).toList();
      expect(
        encodedStream.map(utf8.decode).toList(),
        equals(['{"a":1}', '[true,null]']),
      );

      // Fusing koch converters with dart:convert converters.
      final toJsonString = koch.encoder.fuse(utf8.decoder);
      expect(toJsonString.convert({'x': [1, 2]}), equals('{"x":[1,2]}'));
      final fromStringViaUtf8 = utf8.encoder.fuse(koch.decoder);
      expect(fromStringViaUtf8.convert('{"x":[1,2]}'), equals({'x': [1, 2]}));
    });

    test('KochEncoder matches dart:convert on custom objects, surrogates, and errors', () {
      final stdUtf8Enc = JsonUtf8Encoder();
      final kochEnc = KochEncoder();

      // Unpaired surrogates -> U+FFFD replacement bytes
      final loneHigh = {'s': 'a\uD800b'};
      final loneLow = {'s': 'a\uDC00b'};
      expect(kochEnc.convert(loneHigh), equals(stdUtf8Enc.convert(loneHigh)));
      expect(kochEnc.convert(loneLow), equals(stdUtf8Enc.convert(loneLow)));

      // Custom toJson() and toEncodable
      expect(
        utf8.decode(kochEnc.convert(_CustomToJson(7))),
        equals('{"v":7}'),
      );
      final customEnc = KochEncoder(toEncodable: (o) => 'enc:$o');
      expect(
        utf8.decode(customEnc.convert(DateTime.utc(2026))),
        equals('"enc:${DateTime.utc(2026)}"'),
      );

      // Cycle detection
      final cyclicList = <Object?>[];
      cyclicList.add(cyclicList);
      expect(() => kochEnc.convert(cyclicList), throwsA(isA<JsonCyclicError>()));

      final cyclicMap = <String, Object?>{};
      cyclicMap['self'] = cyclicMap;
      expect(() => kochEnc.convert(cyclicMap), throwsA(isA<JsonCyclicError>()));

      // Non-finite doubles and non-String map keys
      expect(() => kochEnc.convert(double.nan), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(() => kochEnc.convert(double.infinity), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(() => kochEnc.convert(double.negativeInfinity), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(() => kochEnc.convert({1: 'a'}), throwsA(isA<JsonUnsupportedObjectError>()));
      expect(() => kochEnc.convert(Object()), throwsA(isA<JsonUnsupportedObjectError>()));
    });
  });

  group('KochKeySet and typed list readers', () {
    test('nextKeyId matches 0..40+ byte keys, escapes, UTF-8, and unknown keys', () {
      final keys = KochKeySet([
        '',
        'a',
        'id',
        'type',
        'status',
        'created_at',
        'twelve_bytes',
        'thirteen_byte',
        'prefix_1_AAAA_tail',
        'prefix_1_BBBB_tail', // same first-8 & last-4 bytes, different middle!
        'café',
      ]);

      expect(keys.length, equals(11));
      expect(keys[2], equals('id'));
      expect(() => KochKeySet(['dup', 'dup']), throwsArgumentError);

      final payload = jsonEncode({
        '': 0,
        'a': 1,
        'id': 2,
        'type': 3,
        'status': 4,
        'created_at': 5,
        'twelve_bytes': 6,
        'thirteen_byte': 7,
        'prefix_1_AAAA_tail': 8,
        'prefix_1_BBBB_tail': 9,
        'café': 10,
        'unknown_key': {'nested': [1, 2, 3]},
        'prefix_1_CCCC_tail': 999, // same prefix/suffix, not in key set!
      });
      // Pad with trailing spaces so we test both _byteData == null and != null.
      for (final padded in [payload, '$payload${' ' * 300}']) {
        final r = KochReader(Uint8List.fromList(utf8.encode(padded)));
        final seen = <int, int>{};
        var unknownCount = 0;
        r.beginObject();
        for (int id; (id = r.nextKeyId(keys)) != KochKeySet.end;) {
          if (id == KochKeySet.unknown) {
            unknownCount++;
            r.skipValue();
          } else {
            seen[id] = r.readInt();
          }
        }
        r.expectEnd();
        expect(unknownCount, equals(2));
        for (var i = 0; i < 11; i++) {
          expect(seen[i], equals(i));
        }
      }

      // Escaped ASCII key `\u0069d` must still match `id` (index 2).
      final escapedBytes = Uint8List.fromList(utf8.encode(r'{"\u0069d":42}'));
      final r2 = KochReader(escapedBytes);
      r2.beginObject();
      expect(r2.nextKeyId(keys), equals(2));
      expect(r2.readInt(), equals(42));
      expect(r2.nextKeyId(keys), equals(KochKeySet.end));
      r2.expectEnd();

      // Empty object and empty key set.
      final emptyKeys = KochKeySet([]);
      final r3 = KochReader(Uint8List.fromList(utf8.encode('{}')));
      r3.beginObject();
      expect(r3.nextKeyId(emptyKeys), equals(KochKeySet.end));
      r3.expectEnd();
    });

    test('readDoubleList and readIntList parse typed arrays strictly', () {
      final r = KochReader();

      // Empty arrays
      r.reset(Uint8List.fromList(utf8.encode('[]')));
      expect(r.readDoubleList(), isEmpty);
      r.reset(Uint8List.fromList(utf8.encode(' [ ] ')));
      expect(r.readIntList(), isEmpty);

      // Large Float64List (> 64 elements to exercise scratch growth)
      final expectedDoubles = List<double>.generate(
        200,
        (i) => (i - 100) * 0.125 + 1e-6,
      );
      r.reset(Uint8List.fromList(utf8.encode(jsonEncode(expectedDoubles))));
      final decodedDoubles = r.readDoubleList();
      r.expectEnd();
      expect(decodedDoubles, isA<Float64List>());
      expect(decodedDoubles.length, equals(200));
      for (var i = 0; i < 200; i++) {
        expect(decodedDoubles[i], equals(expectedDoubles[i]));
      }

      // Ints inside readDoubleList
      r.reset(Uint8List.fromList(utf8.encode('[0, -1, 42, 3.5, 1e2]')));
      expect(r.readDoubleList(), equals([0.0, -1.0, 42.0, 3.5, 100.0]));

      // Typed int list
      final expectedInts = [-9223372036854775808, -1, 0, 7, 9223372036854775807];
      r.reset(Uint8List.fromList(utf8.encode(jsonEncode(expectedInts))));
      expect(r.readIntList(), equals(expectedInts));
      r.expectEnd();

      // Rejections
      r.reset(Uint8List.fromList(utf8.encode('[1, 2.5]')));
      expect(() => r.readIntList(), throwsFormatException);
      r.reset(Uint8List.fromList(utf8.encode('[1, 2,]')));
      expect(() => r.readDoubleList(), throwsFormatException);
      r.reset(Uint8List.fromList(utf8.encode('["not_a_num"]')));
      expect(() => r.readDoubleList(), throwsFormatException);
      r.reset(Uint8List.fromList(utf8.encode('{}')));
      expect(() => r.readIntList(), throwsFormatException);
    });
  });

  group('KochWriter', () {
    test('zero-Map writer matches JsonUtf8Encoder byte-for-byte', () {
      final kId = KochWriter.encodeKey('id');
      final kLong = KochWriter.encodeKey('a_long_key_exceeding_sixteen_bytes');
      final kEsc = KochWriter.encodeKey('quote"key\n');

      final w = KochWriter();
      w
        ..beginObject()
        ..writeRawKey(kId)
        ..writeInt(42)
        ..writeStringField('name', 'Matteo "Koch"\nCafé 🚀')
        ..writeDoubleField('amount', 19.99)
        ..writeBoolField('active', true)
        ..writeBoolField('archived', false)
        ..writeNullField('note')
        ..writeRawKey(kLong)
        ..writeIntList([-9223372036854775808, 0, 99, 9223372036854775807])
        ..writeKey('coords')
        ..writeDoubleList(Float64List.fromList([-122.4194, 37.7749, -0.0]))
        ..writeRawKey(kEsc)
        ..beginArray()
        ..writeNull()
        ..writeBool(true)
        ..writeString('hi')
        ..writeValue({'nested': _CustomToJson(7)})
        ..endArray()
        ..endObject();

      final viewLen = w.viewBytes().length;
      final out = w.takeBytes();
      expect(out.length, equals(viewLen));
      expect(w.length, equals(0));
      expect(w.depth, equals(0));

      final expected = JsonUtf8Encoder().convert({
        'id': 42,
        'name': 'Matteo "Koch"\nCafé 🚀',
        'amount': 19.99,
        'active': true,
        'archived': false,
        'note': null,
        'a_long_key_exceeding_sixteen_bytes': [
          -9223372036854775808,
          0,
          99,
          9223372036854775807,
        ],
        'coords': [-122.4194, 37.7749, -0.0],
        'quote"key\n': [null, true, 'hi', {'nested': _CustomToJson(7)}],
      });
      expect(out, equals(expected));

      // Round-trip typed arrays with KochReader
      final r = KochReader(out);
      r.beginObject();
      for (String? k; (k = r.nextKey()) != null;) {
        if (k == 'coords') {
          expect(r.readDoubleList(), equals([-122.4194, 37.7749, -0.0]));
        } else if (k == 'a_long_key_exceeding_sixteen_bytes') {
          expect(
            r.readIntList(),
            equals([-9223372036854775808, 0, 99, 9223372036854775807]),
          );
        } else {
          r.skipValue();
        }
      }
      r.expectEnd();
    });

    test('enforces container state, non-finite doubles, and cycles', () {
      final w = KochWriter();
      expect(() => w.endObject(), throwsStateError);
      expect(() => w.endArray(), throwsStateError);
      expect(() => w.writeKey('k'), throwsStateError);

      w.beginObject();
      w.writeKey('k');
      expect(() => w.endObject(), throwsStateError);
      expect(() => w.writeKey('k2'), throwsStateError);
      expect(() => w.takeBytes(), throwsStateError);
      w.writeInt(1);
      w.endObject();
      expect(utf8.decode(w.takeBytes()), equals('{"k":1}'));

      w.beginArray();
      expect(() => w.writeKey('k'), throwsStateError);
      expect(() => w.writeIntField('k', 1), throwsStateError);
      w.endArray();
      expect(utf8.decode(w.takeBytes()), equals('[]'));

      expect(
        () => KochWriter().writeDouble(double.nan),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );

      final cyclic = <Object?>[];
      cyclic.add(cyclic);
      expect(
        () => KochWriter().writeValue(cyclic),
        throwsA(isA<JsonCyclicError>()),
      );
    });
  });

  group('NDJSON and multi-document cursor', () {
    test('KochReader.hasNext iterates whitespace-delimited and NDJSON streams', () {
      final raw = Uint8List.fromList(utf8.encode(
        '  {"id":1}\n{"id":2}\r\n\n  {"id":3}  [4,5]  "end"  ',
      ));
      final r = KochReader(raw);
      final out = <Object?>[];
      while (r.hasNext()) {
        out.add(r.readValue());
      }
      r.expectEnd();
      expect(out, equals([{'id': 1}, {'id': 2}, {'id': 3}, [4, 5], 'end']));

      // Empty / whitespace-only buffer
      r.reset(Uint8List.fromList(utf8.encode(' \r\n\t ')));
      expect(r.hasNext(), isFalse);

      // Calling hasNext inside an open container must fail
      r.reset(Uint8List.fromList(utf8.encode('{"a":1}')));
      r.beginObject();
      expect(() => r.hasNext(), throwsFormatException);
    });

    test('KochNdjsonDecoder.decodeAll handles LF, CRLF, blank lines, and no trailing newline', () {
      final bytes = Uint8List.fromList(utf8.encode(
        '\n  \r\n{"a":1,"s":"café"}\r\n\n{"a":2,"s":"🚀"}\n  \t \n42',
      ));
      expect(
        kochNdjson.decodeAll(bytes),
        equals([
          {'a': 1, 's': 'café'},
          {'a': 2, 's': '🚀'},
          42,
        ]),
      );

      // Reject two JSON values on a single NDJSON line
      expect(
        () => kochNdjson.decodeAll(Uint8List.fromList(utf8.encode('{"a":1} {"b":2}\n'))),
        throwsFormatException,
      );
      // Reject illegal control char on an otherwise blank line
      expect(
        () => kochNdjson.decodeAll(Uint8List.fromList([0x00, 0x0A])),
        throwsFormatException,
      );
    });

    test('Stream.transform(kochNdjson) decodes arbitrary chunk splits including split UTF-8', () async {
      final lines = [
        {'id': 1, 'text': 'hello 🌍 café 日本語'},
        {'id': 2, 'vals': [1, 2.5, true, null]},
        {'id': 3, 'text': 'no trailing newline'},
      ];
      final full = Uint8List.fromList(utf8.encode(
        '${jsonEncode(lines[0])}\r\n\n${jsonEncode(lines[1])}\n   \n${jsonEncode(lines[2])}',
      ));

      // Split into tiny 3-byte chunks (guaranteed to split UTF-8 code points, keys, numbers, CRLF)
      final tinyChunks = <List<int>>[];
      for (var i = 0; i < full.length; i += 3) {
        final end = i + 3 < full.length ? i + 3 : full.length;
        tinyChunks.add(full.sublist(i, end));
      }
      // Include empty chunks and plain List<int> chunks too
      tinyChunks.insert(0, const <int>[]);
      tinyChunks.insert(2, List<int>.from(tinyChunks.removeAt(2)));

      final decoded = await Stream<List<int>>.fromIterable(tinyChunks)
          .transform(kochNdjson)
          .toList();
      expect(decoded, equals(lines));

      // Stream error propagation on malformed NDJSON line
      final badStream = Stream<List<int>>.fromIterable([
        utf8.encode('{"ok":1}\n'),
        utf8.encode('{"bad": tru}\n'),
      ]);
      await expectLater(
        badStream.transform(kochNdjson).toList(),
        throwsFormatException,
      );
    });
  });

  group('Adversarial truncation and deterministic fuzzing', () {
    test('every prefix truncation throws FormatException (never RangeError)', () {
      const samples = [
        '{"a":[1,-2.5e+3,true,false,null,"hello \\"world\\" \\u00e9 \\ud83d\\ude80 café 日本語"],"b":{}}',
        '{"k1":0,"k2":123456789012345678,"k3":-0.0005,"k4":"\\b\\f\\n\\r\\t\\\\\\/"}',
      ];
      final dec = KochDecoder();
      final strDec = KochStringDecoder();
      final reader = KochReader();

      for (final sample in samples) {
        final bytes = Uint8List.fromList(utf8.encode(sample));
        for (var cut = 0; cut < bytes.length; cut++) {
          final prefix = bytes.sublist(0, cut);
          expect(
            () => dec.decodeBytes(prefix),
            throwsFormatException,
            reason: 'Bytes truncation at $cut did not throw FormatException',
          );
          expect(
            () {
              reader.reset(prefix);
              reader.skipValue();
              reader.expectEnd();
            },
            throwsFormatException,
            reason: 'skipValue truncation at $cut did not throw FormatException',
          );
        }
        for (var cut = 0; cut < sample.length; cut++) {
          final prefixStr = sample.substring(0, cut);
          expect(
            () => strDec.convert(prefixStr),
            throwsFormatException,
            reason: 'String truncation at $cut did not throw FormatException',
          );
        }
      }
    });

    test('deterministic byte-mutation fuzzing only returns value or FormatException', () {
      final rng = Random(42);
      final dec = KochDecoder();
      final strDec = KochStringDecoder();
      final reader = KochReader();
      final base = Uint8List.fromList(utf8.encode(
        '{"id":12345,"name":"Matteo \\"Koch\\"","tags":["a","café","🚀"],"v":1.25e-2,"ok":true,"n":null}',
      ));

      for (var iter = 0; iter < 500; iter++) {
        final mutated = Uint8List.fromList(base);
        final edits = 1 + rng.nextInt(4);
        for (var e = 0; e < edits; e++) {
          mutated[rng.nextInt(mutated.length)] = rng.nextInt(256);
        }

        var decOk = false;
        try {
          dec.decodeBytes(mutated);
          decOk = true;
        } on FormatException {
          decOk = false;
        }

        var skipOk = false;
        try {
          reader.reset(mutated);
          reader.skipValue();
          reader.expectEnd();
          skipOk = true;
        } on FormatException {
          skipOk = false;
        }

        expect(skipOk, equals(decOk), reason: 'skipValue disagreed on fuzz #$iter');

        String? asStr;
        try {
          asStr = utf8.decode(mutated);
        } on FormatException {
          asStr = null;
        }
        if (asStr != null) {
          var strOk = false;
          try {
            strDec.convert(asStr);
            strOk = true;
          } on FormatException {
            strOk = false;
          }
          expect(strOk, equals(decOk), reason: 'String decoder disagreed on fuzz #$iter');
        }
      }
    });
  });

  group('Real-world multi-MB dataset parity', () {
    final dataDir = Directory('benchmark/data');
    if (dataDir.existsSync()) {
      final files = dataDir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList()
        ..sort((a, b) => a.lengthSync().compareTo(b.lengthSync()));

      for (final file in files) {
        final name = file.uri.pathSegments.last;
        test('exact parity on $name', () {
          final bytes = file.readAsBytesSync();
          final expected = _stdFused.convert(bytes);
          expect(kochDecodeBytes(bytes), equals(expected));
          if (bytes.length < 5 * 1024 * 1024) {
            expect(kochDecode(utf8.decode(bytes)), equals(expected));
            final reencoded = koch.encoder.convert(expected);
            expect(koch.decoder.convert(reencoded), equals(expected));
          }
        });
      }
    }
  });
}

final class _CustomToJson {
  _CustomToJson(this.v);
  final int v;
  Map<String, Object?> toJson() => {'v': v};
}
