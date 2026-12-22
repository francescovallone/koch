import 'dart:async';
import 'dart:typed_data';

import 'reader.dart';

/// Stateless streaming decoder for NDJSON (Newline-Delimited JSON / JSON Lines).
///
/// Decodes `Stream<List<int>>` chunks record-by-record with constant memory,
/// zero-copy line slicing inside chunks, a warm per-stream key cache, and
/// strict RFC 8259 + UTF-8 validation on every record.
///
/// Blank and whitespace-only lines (` `, `\t`, `\r`, `\n`) are ignored, and
/// both LF (`\n`) and CRLF (`\r\n`) line endings are supported. Because
/// [KochNdjsonDecoder] holds no mutable state, a single `const` instance (such
/// as `kochNdjson`) can safely transform many concurrent streams.
///
/// ```dart
/// await for (final record in byteStream.transform(kochNdjson)) {
///   print(record);
/// }
/// ```
final class KochNdjsonDecoder
    extends StreamTransformerBase<List<int>, Object?> {
  /// Creates a stateless NDJSON decoder enforcing [maxDepth] per record.
  const KochNdjsonDecoder({this.maxDepth = 512});

  /// Maximum allowed container nesting depth for each JSON record.
  final int maxDepth;

  /// Synchronously decodes all NDJSON records in [bytes] into a `List<Object?>`.
  ///
  /// Blank and whitespace-only lines are skipped. Throws a [FormatException]
  /// if any non-empty line is not a single valid RFC 8259 UTF-8 JSON value.
  List<Object?> decodeAll(Uint8List bytes) {
    final reader = KochReader(null, maxDepth);
    final results = <Object?>[];
    final len = bytes.length;
    var start = 0;

    try {
      while (start < len) {
        final nl = _indexOfNewline(bytes, start, len);
        final end = nl == -1 ? len : nl;
        if (_hasNonWhitespace(bytes, start, end)) {
          results.add(
            reader.decodeAll(Uint8List.sublistView(bytes, start, end)),
          );
        }
        if (nl == -1) break;
        start = nl + 1;
      }
      return results;
    } finally {
      reader.detach();
    }
  }

  /// Transforms a stream of UTF-8 byte chunks into a stream of decoded JSON
  /// values, emitting one value per non-empty NDJSON line.
  @override
  Stream<Object?> bind(Stream<List<int>> stream) async* {
    final reader = KochReader(null, maxDepth);
    final carry = BytesBuilder(copy: false);

    try {
      await for (final rawChunk in stream) {
        if (rawChunk.isEmpty) continue;
        final chunk =
            rawChunk is Uint8List ? rawChunk : Uint8List.fromList(rawChunk);
        final len = chunk.length;
        var pos = 0;

        // If a partial line was carried from previous chunks, finish it first.
        if (carry.isNotEmpty) {
          final nl = _indexOfNewline(chunk, 0, len);
          if (nl == -1) {
            carry.add(chunk);
            continue;
          }
          if (nl > 0) {
            carry.add(Uint8List.sublistView(chunk, 0, nl));
          }
          final line = carry.takeBytes();
          if (_hasNonWhitespace(line, 0, line.length)) {
            yield reader.decodeAll(line);
          }
          pos = nl + 1;
        }

        // Fast zero-copy path for every complete line contained in `chunk`.
        while (pos < len) {
          final nl = _indexOfNewline(chunk, pos, len);
          if (nl == -1) {
            carry.add(
              pos == 0 ? chunk : Uint8List.sublistView(chunk, pos, len),
            );
            break;
          }
          if (_hasNonWhitespace(chunk, pos, nl)) {
            yield reader.decodeAll(Uint8List.sublistView(chunk, pos, nl));
          }
          pos = nl + 1;
        }
      }

      // Emit final record when the stream does not end with a trailing `\n`.
      if (carry.isNotEmpty) {
        final line = carry.takeBytes();
        if (_hasNonWhitespace(line, 0, line.length)) {
          yield reader.decodeAll(line);
        }
      }
    } finally {
      reader.detach();
    }
  }

  @pragma('vm:prefer-inline')
  static int _indexOfNewline(Uint8List bytes, int start, int end) {
    for (var i = start; i < end; i++) {
      if (bytes[i] == 0x0A) return i;
    }
    return -1;
  }

  @pragma('vm:prefer-inline')
  static bool _hasNonWhitespace(Uint8List bytes, int start, int end) {
    for (var i = start; i < end; i++) {
      final b = bytes[i];
      if (b != 0x20 && b != 0x09 && b != 0x0D && b != 0x0A) return true;
    }
    return false;
  }
}
