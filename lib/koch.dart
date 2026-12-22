import 'dart:convert';
import 'dart:typed_data';

import 'src/ndjson.dart';
import 'src/utf8_decoder.dart';

export 'src/key_set.dart' show KochKeySet;
export 'src/ndjson.dart' show KochNdjsonDecoder;
export 'src/reader.dart' show JsonToken, KochReader;
export 'src/utf8_decoder.dart'
    show KochCodec, KochDecoder, KochStringCodec, KochStringDecoder;
export 'src/utf8_encoder.dart' show KochEncoder;
export 'src/writer.dart' show KochWriter;

/// Default UTF-8 JSON codec, drop-in interchangeable with `json.fuse(utf8)`.
///
/// - `koch.decoder` is a `Converter<List<int>, Object?>` interchangeable with
///   `utf8.decoder.fuse(json.decoder)`.
/// - `koch.encoder` is a `Converter<Object?, List<int>>` interchangeable with
///   `json.encoder.fuse(utf8.encoder)` and [JsonUtf8Encoder].
///
/// Do not invoke the shared instance re-entrantly (for example inside a
/// `toJson()` callback). Create a dedicated [KochCodec] or [KochEncoder] when
/// re-entrant or isolated state is needed.
final KochCodec koch = KochCodec();

/// Default [String] JSON codec, drop-in interchangeable with `dart:convert`'s `json`.
///
/// `kochString.decoder` is a `Converter<String, Object?>` interchangeable with
/// `json.decoder`.
final KochStringCodec kochString = KochStringCodec();

/// Default stateless NDJSON (JSON Lines) streaming decoder.
///
/// Safe to reuse across concurrent `Stream<List<int>>.transform(kochNdjson)`
/// pipelines.
const KochNdjsonDecoder kochNdjson = KochNdjsonDecoder();

/// Decodes a UTF-8 JSON [Uint8List] into standard Dart values (`Map<String, dynamic>`,
/// `List<dynamic>`, `String`, `int`, `double`, `bool`, or `null`).
///
/// Enforces strict RFC 8259 grammar and strict UTF-8 (RFC 3629) validation,
/// throwing a [FormatException] on invalid input or excessive nesting depth.
Object? kochDecodeBytes(Uint8List bytes) => koch.decoder.decodeBytes(bytes);

/// Encodes [object] directly into compact UTF-8 JSON bytes as a standalone [Uint8List].
///
/// Throws [JsonCyclicError] on cyclic object graphs and
/// [JsonUnsupportedObjectError] on non-finite doubles, non-`String` map keys,
/// or objects without a `toJson()` method.
Uint8List kochEncodeBytes(Object? object) => koch.encoder.convert(object);

/// Decodes a JSON [String] into standard Dart values with strict RFC 8259 validation.
///
/// Throws a [FormatException] on invalid JSON syntax or excessive nesting depth.
Object? kochDecode(String source) => kochString.decoder.convert(source);
