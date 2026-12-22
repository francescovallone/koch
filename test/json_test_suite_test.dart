import 'dart:convert';
import 'dart:io';

import 'package:koch/koch.dart';
import 'package:test/test.dart';

/// Runs the official nst/JSONTestSuite (`test_parsing/`) against:
/// - `KochDecoder` (UTF-8 bytes)
/// - `KochStringDecoder` (String, when input is valid UTF-8)
/// - `KochReader.skipValue()` + `expectEnd()` (zero-alloc validator)
///
/// Fixtures are loaded from `benchmark/data/json_test_suite/test_parsing` when
/// present (gitignored).
void main() {
  final dir = Directory('benchmark/data/json_test_suite/test_parsing');
  if (!dir.existsSync()) {
    test('JSONTestSuite fixtures not downloaded (skipped)', () {
      expect(dir.existsSync(), isFalse);
    });
    return;
  }

  final files = dir
      .listSync()
      .whereType<File>()
      .where((f) => f.path.endsWith('.json'))
      .toList()
    ..sort((a, b) => a.path.compareTo(b.path));

  final stdFused = utf8.decoder.fuse(json.decoder);
  final decoder = KochDecoder();
  final strDecoder = KochStringDecoder();
  final reader = KochReader();

  group('nst/JSONTestSuite (${files.length} cases)', () {
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      final bytes = file.readAsBytesSync();

      if (name.startsWith('y_')) {
        test('ACCEPT $name', () {
          final actual = decoder.decodeBytes(bytes);
          final expected = stdFused.convert(bytes);
          expect(actual, equals(expected), reason: 'Bytes parity failed');

          final asStr = utf8.decode(bytes);
          expect(
            strDecoder.convert(asStr),
            equals(expected),
            reason: 'String parity failed',
          );

          reader.reset(bytes);
          reader.skipValue();
          reader.expectEnd();

          // Round-trip via KochEncoder -> KochDecoder (preserving -0.0 / doubles / escapes)
          final encoded = koch.encoder.convert(actual);
          expect(
            decoder.decodeBytes(encoded),
            equals(expected),
            reason: 'KochEncoder round-trip failed on $name',
          );
        });
      } else if (name.startsWith('n_')) {
        test('REJECT $name', () {
          expect(
            () => decoder.decodeBytes(bytes),
            throwsFormatException,
            reason: 'KochDecoder accepted invalid $name',
          );
          expect(
            () {
              reader.reset(bytes);
              reader.skipValue();
              reader.expectEnd();
            },
            throwsFormatException,
            reason: 'KochReader.skipValue accepted invalid $name',
          );

          // If bytes are valid UTF-8, String decoder must also reject!
          String? asStr;
          try {
            asStr = utf8.decode(bytes);
          } on FormatException {
            asStr = null;
          }
          if (asStr != null) {
            expect(
              () => strDecoder.convert(asStr!),
              throwsFormatException,
              reason: 'KochStringDecoder accepted invalid $name',
            );
          }
        });
      } else if (name.startsWith('i_')) {
        test('IMPL-DEFINED $name (must not crash or stack-overflow)', () {
          var bytesAccepted = false;
          try {
            decoder.decodeBytes(bytes);
            bytesAccepted = true;
          } on FormatException {
            bytesAccepted = false;
          }

          var skipAccepted = false;
          try {
            reader.reset(bytes);
            reader.skipValue();
            reader.expectEnd();
            skipAccepted = true;
          } on FormatException {
            skipAccepted = false;
          }

          // Strict consistency: eager decode and skipValue must agree!
          expect(
            skipAccepted,
            equals(bytesAccepted),
            reason: 'skipValue disagreed with decodeBytes on $name',
          );

          String? asStr;
          try {
            asStr = utf8.decode(bytes);
          } on FormatException {
            asStr = null;
          }
          if (asStr != null) {
            try {
              strDecoder.convert(asStr);
            } on FormatException {
              // Acceptable for i_* cases.
            }
          }
        });
      }
    }
  });
}
