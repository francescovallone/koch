import 'dart:convert';
import 'dart:typed_data';

import 'reader.dart';
import 'string_decoder.dart';
import 'utf8_encoder.dart';

/// Strict RFC 8259 + UTF-8 JSON decoder directly interchangeable with
/// `utf8.decoder.fuse(json.decoder)` (`Converter<List<int>, Object?>`).
///
/// Supports both one-shot [convert] / [decodeBytes] and chunked/stream
/// conversion via [startChunkedConversion] / [bind] (e.g. `stream.transform(koch.decoder)`).
///
/// Reuse a single [KochDecoder] instance across sequential calls to keep its
/// bounded object-key interning cache and scratch buffers warm. Do not invoke
/// the same instance concurrently across overlapping async operations.
final class KochDecoder extends Converter<List<int>, Object?> {
  /// Creates a UTF-8 JSON decoder enforcing a nesting limit of [maxDepth].
  ///
  /// Throws a [RangeError] if [maxDepth] is less than `1`.
  KochDecoder({this.maxDepth = 512}) : _reader = KochReader(null, maxDepth);

  /// Maximum allowed container nesting depth before throwing [FormatException].
  final int maxDepth;

  final KochReader _reader;
  StringJsonDecoder? _stringDecoder;

  /// Converts a UTF-8 JSON byte sequence into standard Dart values.
  ///
  /// Uses a zero-copy fast path when [input] is already a [Uint8List].
  /// Throws a [FormatException] on invalid RFC 8259 syntax, invalid UTF-8 bytes,
  /// trailing tokens, or nesting deeper than [maxDepth].
  @override
  Object? convert(List<int> input) =>
      _reader.decodeAll(input is Uint8List ? input : Uint8List.fromList(input));

  /// Starts a chunked byte-to-object conversion feeding decoded output to [sink].
  ///
  /// Incoming chunks are buffered and validated as a complete UTF-8 JSON
  /// document when the returned sink is closed.
  @override
  Sink<List<int>> startChunkedConversion(Sink<Object?> sink) =>
      _KochDecoderSink(this, sink);

  /// Fast-path decode when the caller already holds a [Uint8List].
  ///
  /// Equivalent to [convert], avoiding the `is Uint8List` check.
  Object? decodeBytes(Uint8List bytes) => _reader.decodeAll(bytes);

  /// Decodes a JSON [String] into standard Dart values with strict RFC 8259 validation.
  ///
  /// Throws a [FormatException] on invalid syntax or nesting deeper than [maxDepth].
  Object? decodeString(String source) =>
      (_stringDecoder ??= StringJsonDecoder(maxDepth: maxDepth)).decode(source);
}

/// Strict RFC 8259 JSON [String] decoder directly interchangeable with
/// `json.decoder` (`Converter<String, Object?>`).
///
/// Reuse a single instance across sequential calls to keep its object-key cache
/// and scratch buffers warm.
final class KochStringDecoder extends Converter<String, Object?> {
  /// Creates a [String] JSON decoder enforcing a nesting limit of [maxDepth].
  KochStringDecoder({this.maxDepth = 512})
      : _decoder = StringJsonDecoder(maxDepth: maxDepth);

  /// Maximum allowed container nesting depth before throwing [FormatException].
  final int maxDepth;
  final StringJsonDecoder _decoder;

  /// Decodes [input] into standard Dart values with strict RFC 8259 validation.
  ///
  /// Throws a [FormatException] on invalid syntax or nesting deeper than [maxDepth].
  @override
  Object? convert(String input) => _decoder.decode(input);

  /// Starts a chunked [String]-to-object conversion feeding decoded output to [sink].
  @override
  Sink<String> startChunkedConversion(Sink<Object?> sink) =>
      _KochStringDecoderSink(this, sink);
}

/// UTF-8 JSON [Codec] directly interchangeable with `json.fuse(utf8)`
/// (`Codec<Object?, List<int>>`).
///
/// Both [decoder] (`Converter<List<int>, Object?>`) and [encoder]
/// (`Converter<Object?, List<int>>`) can be passed anywhere the corresponding
/// `dart:convert` fused converter is accepted.
final class KochCodec extends Codec<Object?, List<int>> {
  /// Creates a UTF-8 JSON codec with an optional nesting [maxDepth] for
  /// decoding and [toEncodable] fallback for encoding custom objects.
  KochCodec({
    this.maxDepth = 512,
    Object? Function(Object? nonEncodable)? toEncodable,
  })  : _decoder = KochDecoder(maxDepth: maxDepth),
        _encoder = KochEncoder(toEncodable: toEncodable);

  /// Maximum allowed container nesting depth enforced by [decoder].
  final int maxDepth;
  final KochDecoder _decoder;
  final KochEncoder _encoder;

  /// The UTF-8 JSON decoder (`Converter<List<int>, Object?>`).
  @override
  KochDecoder get decoder => _decoder;

  /// The UTF-8 JSON encoder (`Converter<Object?, List<int>>`).
  @override
  KochEncoder get encoder => _encoder;
}

/// [String] JSON [Codec] directly interchangeable with `dart:convert`'s `json`
/// (`Codec<Object?, String>`).
final class KochStringCodec extends Codec<Object?, String> {
  /// Creates a [String] JSON codec with an optional nesting [maxDepth] for
  /// decoding and [toEncodable] fallback for encoding custom objects.
  KochStringCodec({
    this.maxDepth = 512,
    Object? Function(Object? nonEncodable)? toEncodable,
  })  : _decoder = KochStringDecoder(maxDepth: maxDepth),
        _encoder = JsonEncoder(toEncodable);

  /// Maximum allowed container nesting depth enforced by [decoder].
  final int maxDepth;
  final KochStringDecoder _decoder;
  final JsonEncoder _encoder;

  /// The [String] JSON decoder (`Converter<String, Object?>`).
  @override
  KochStringDecoder get decoder => _decoder;

  /// The [String] JSON encoder (`Converter<Object?, String>`).
  @override
  JsonEncoder get encoder => _encoder;
}

final class _KochDecoderSink extends ByteConversionSinkBase {
  _KochDecoderSink(this._decoder, this._out);

  final KochDecoder _decoder;
  final Sink<Object?> _out;
  final BytesBuilder _builder = BytesBuilder(copy: false);

  @override
  void add(List<int> chunk) {
    _builder.add(chunk);
  }

  @override
  void close() {
    final bytes = _builder.takeBytes();
    _out.add(_decoder.decodeBytes(bytes));
    _out.close();
  }
}

final class _KochStringDecoderSink implements Sink<String> {
  _KochStringDecoderSink(this._decoder, this._out);

  final KochStringDecoder _decoder;
  final Sink<Object?> _out;
  final StringBuffer _buffer = StringBuffer();

  @override
  void add(String chunk) {
    _buffer.write(chunk);
  }

  @override
  void close() {
    _out.add(_decoder.convert(_buffer.toString()));
    _buffer.clear();
    _out.close();
  }
}
