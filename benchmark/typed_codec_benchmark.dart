import 'dart:convert';
import 'dart:typed_data';

import 'package:koch/koch.dart';

import 'corpus.dart';

// Benchmarks full typed model deserialization & serialization:
// - Decode: KochReader + KochKeySet (zero-Map) vs KochReader.nextKey vs dart:convert + fromJson
// - Encode: KochWriter (zero-Map) vs KochEncoder (toJson Map) vs JsonUtf8Encoder (toJson Map)
// - Numeric arrays: KochReader.readDoubleList (Float64List) vs dart:convert

int _sink = 0;

final class ApiEvent {
  ApiEvent({
    required this.id,
    required this.type,
    required this.userId,
    required this.status,
    required this.createdAt,
    required this.amount,
    required this.retries,
    required this.archived,
    required this.note,
  });

  factory ApiEvent.fromJson(Map<String, dynamic> m) => ApiEvent(
        id: m['id'] as int,
        type: m['type'] as String,
        userId: m['user_id'] as int,
        status: m['status'] as String,
        createdAt: m['created_at'] as String,
        amount: (m['amount'] as num).toDouble(),
        retries: m['retries'] as int,
        archived: m['archived'] as bool,
        note: m['note'] as String?,
      );

  final int id;
  final String type;
  final int userId;
  final String status;
  final String createdAt;
  final double amount;
  final int retries;
  final bool archived;
  final String? note;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'type': type,
        'user_id': userId,
        'status': status,
        'created_at': createdAt,
        'amount': amount,
        'retries': retries,
        'archived': archived,
        'note': note,
      };
}

final _rootKeys = KochKeySet(['total', 'items']);
final _eventKeys = KochKeySet([
  'id',
  'type',
  'user_id',
  'status',
  'created_at',
  'amount',
  'retries',
  'archived',
  'note',
]);

final _kTotal = KochWriter.encodeKey('total');
final _kItems = KochWriter.encodeKey('items');
final _kId = KochWriter.encodeKey('id');
final _kType = KochWriter.encodeKey('type');
final _kUserId = KochWriter.encodeKey('user_id');
final _kStatus = KochWriter.encodeKey('status');
final _kCreatedAt = KochWriter.encodeKey('created_at');
final _kAmount = KochWriter.encodeKey('amount');
final _kRetries = KochWriter.encodeKey('retries');
final _kArchived = KochWriter.encodeKey('archived');
final _kNote = KochWriter.encodeKey('note');

double _measureMbPerSec(
  int byteLength,
  int Function() fn, {
  int warmupMs = 200,
  int measureMs = 800,
  int minIterations = 3,
}) {
  _sink ^= fn();
  final warm = Stopwatch()..start();
  while (warm.elapsedMilliseconds < warmupMs) {
    _sink ^= fn();
  }
  var iters = 0;
  final sw = Stopwatch()..start();
  while (iters < minIterations || sw.elapsedMilliseconds < measureMs) {
    _sink ^= fn();
    iters++;
  }
  sw.stop();
  return (iters * byteLength) / (1024 * 1024) / (sw.elapsedMicroseconds / 1e6);
}

List<ApiEvent> _decodeStd(Converter<List<int>, Object?> fused, Uint8List bytes) {
  final doc = fused.convert(bytes) as Map<String, dynamic>;
  final raw = doc['items'] as List<dynamic>;
  return [for (final m in raw) ApiEvent.fromJson(m as Map<String, dynamic>)];
}

List<ApiEvent> _decodeKochKeySet(KochReader r, Uint8List bytes) {
  r.reset(bytes);
  final events = <ApiEvent>[];
  r.beginObject();
  for (int rk; (rk = r.nextKeyId(_rootKeys)) != KochKeySet.end;) {
    if (rk == 1) {
      r.beginArray();
      while (r.nextElement()) {
        var id = 0;
        var type = '';
        var userId = 0;
        var status = '';
        var createdAt = '';
        var amount = 0.0;
        var retries = 0;
        var archived = false;
        String? note;

        r.beginObject();
        for (int k; (k = r.nextKeyId(_eventKeys)) != KochKeySet.end;) {
          switch (k) {
            case 0:
              id = r.readInt();
            case 1:
              type = r.readString();
            case 2:
              userId = r.readInt();
            case 3:
              status = r.readString();
            case 4:
              createdAt = r.readString();
            case 5:
              amount = r.readDouble();
            case 6:
              retries = r.readInt();
            case 7:
              archived = r.readBool();
            case 8:
              if (r.peek() == JsonToken.nullValue) {
                r.readNull();
                note = null;
              } else {
                note = r.readString();
              }
            default:
              r.skipValue();
          }
        }
        events.add(ApiEvent(
          id: id,
          type: type,
          userId: userId,
          status: status,
          createdAt: createdAt,
          amount: amount,
          retries: retries,
          archived: archived,
          note: note,
        ));
      }
    } else {
      r.skipValue();
    }
  }
  r.expectEnd();
  return events;
}

Uint8List _encodeWriterRawKeys(KochWriter w, List<ApiEvent> events) {
  w
    ..beginObject()
    ..writeRawKey(_kTotal)
    ..writeInt(events.length)
    ..writeRawKey(_kItems)
    ..beginArray();
  for (var i = 0; i < events.length; i++) {
    final e = events[i];
    w
      ..beginObject()
      ..writeRawKey(_kId)
      ..writeInt(e.id)
      ..writeRawKey(_kType)
      ..writeString(e.type)
      ..writeRawKey(_kUserId)
      ..writeInt(e.userId)
      ..writeRawKey(_kStatus)
      ..writeString(e.status)
      ..writeRawKey(_kCreatedAt)
      ..writeString(e.createdAt)
      ..writeRawKey(_kAmount)
      ..writeDouble(e.amount)
      ..writeRawKey(_kRetries)
      ..writeInt(e.retries)
      ..writeRawKey(_kArchived)
      ..writeBool(e.archived)
      ..writeRawKey(_kNote);
    final note = e.note;
    if (note == null) {
      w.writeNull();
    } else {
      w.writeString(note);
    }
    w.endObject();
  }
  w
    ..endArray()
    ..endObject();
  return w.takeBytes();
}

void main() {
  final corpus = buildBenchmarkCorpus(dataDir: '__none__');
  final api = corpus.firstWhere((p) => p.name == 'api_array_500kb');
  final fused = utf8.decoder.fuse(json.decoder);
  final reader = KochReader();
  final writer = KochWriter();
  final kochEnc = KochEncoder();
  final stdEnc = JsonUtf8Encoder();

  // Verify exact parity before timing.
  final eventsStd = _decodeStd(fused, api.utf8Bytes);
  final eventsKeySet = _decodeKochKeySet(reader, api.utf8Bytes);
  if (eventsStd.length != eventsKeySet.length ||
      eventsStd.last.id != eventsKeySet.last.id ||
      eventsStd.last.amount != eventsKeySet.last.amount) {
    throw StateError('Decode parity mismatch');
  }
  final encW = _encodeWriterRawKeys(writer, eventsKeySet);
  final encStd = Uint8List.fromList(stdEnc.convert({
    'total': eventsStd.length,
    'items': [for (final e in eventsStd) e.toJson()],
  }));
  if (encW.length != encStd.length) {
    throw StateError('Encode parity mismatch: ${encW.length} vs ${encStd.length}');
  }

  print('=== Typed Model Deserialization (api_array_500kb, 2500 ApiEvent objects) ===');
  final decKeySetMb = _measureMbPerSec(
    api.byteLength,
    () => _decodeKochKeySet(reader, api.utf8Bytes).length,
  );
  final decStdMb = _measureMbPerSec(
    api.byteLength,
    () => _decodeStd(fused, api.utf8Bytes).length,
  );
  print(
    '  KochReader + KochKeySet: ${decKeySetMb.toStringAsFixed(1)} MB/s '
    '(${(decKeySetMb / decStdMb).toStringAsFixed(2)}x vs dart:convert + fromJson: ${decStdMb.toStringAsFixed(1)} MB/s)',
  );

  print('\n=== Typed Model Serialization (2500 ApiEvent objects -> UTF-8) ===');
  final encWriterMb = _measureMbPerSec(
    encW.length,
    () => _encodeWriterRawKeys(writer, eventsKeySet).length,
  );
  final encKochMapMb = _measureMbPerSec(
    encW.length,
    () => kochEnc.convert({
      'total': eventsKeySet.length,
      'items': [for (final e in eventsKeySet) e.toJson()],
    }).length,
  );
  final encStdMapMb = _measureMbPerSec(
    encW.length,
    () => stdEnc.convert({
      'total': eventsKeySet.length,
      'items': [for (final e in eventsKeySet) e.toJson()],
    }).length,
  );
  print(
    '  KochWriter (zero-Map):   ${encWriterMb.toStringAsFixed(1)} MB/s '
    '(${(encWriterMb / encStdMapMb).toStringAsFixed(2)}x vs JsonUtf8Encoder + toJson: ${encStdMapMb.toStringAsFixed(1)} MB/s)',
  );
  print(
    '  KochEncoder (+ toJson):  ${encKochMapMb.toStringAsFixed(1)} MB/s '
    '(${(encKochMapMb / encStdMapMb).toStringAsFixed(2)}x)',
  );

  // Numeric array Float64List benchmark (100,000 coordinates)
  final floats = Float64List.fromList(
    List<double>.generate(100000, (i) => -140.0 + (i % 8000) * 0.01125),
  );
  writer.writeDoubleList(floats);
  final floatBytes = writer.takeBytes();

  print('\n=== Unboxed Float64List (100,000 doubles, ${(floatBytes.length / 1024).toStringAsFixed(0)} KB) ===');
  final decF64Mb = _measureMbPerSec(floatBytes.length, () {
    reader.reset(floatBytes);
    final out = reader.readDoubleList();
    reader.expectEnd();
    return out.length;
  });
  final decF64StdMb = _measureMbPerSec(floatBytes.length, () {
    final list = fused.convert(floatBytes) as List<dynamic>;
    final out = Float64List(list.length);
    for (var i = 0; i < list.length; i++) {
      out[i] = (list[i] as num).toDouble();
    }
    return out.length;
  });
  final encF64Mb = _measureMbPerSec(floatBytes.length, () {
    writer.writeDoubleList(floats);
    return writer.takeBytes().length;
  });
  final encF64StdMb = _measureMbPerSec(
    floatBytes.length,
    () => stdEnc.convert(floats).length,
  );
  print(
    '  Decode Float64List:      ${decF64Mb.toStringAsFixed(1)} MB/s '
    '(${(decF64Mb / decF64StdMb).toStringAsFixed(2)}x vs dart:convert: ${decF64StdMb.toStringAsFixed(1)} MB/s)',
  );
  print(
    '  Encode Float64List:      ${encF64Mb.toStringAsFixed(1)} MB/s '
    '(${(encF64Mb / encF64StdMb).toStringAsFixed(2)}x vs JsonUtf8Encoder: ${encF64StdMb.toStringAsFixed(1)} MB/s)',
  );

  if (_sink == 0x7fffffff) print(_sink);
}
