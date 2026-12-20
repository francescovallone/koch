import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:koch/koch.dart';

// Benchmarks On-Demand zero-Map extraction with KochReader vs dart:convert
// on real multi-MB workloads (canada.json, twitter.json, large-file.json).

int _sink = 0;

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

int _canadaReader(KochReader r, Uint8List bytes) {
  r.reset(bytes);
  var sum = 0.0;
  var count = 0;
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
                    r.nextElement();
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
  return count ^ sum.toInt();
}

int _canadaStd(Converter<List<int>, Object?> fused, Uint8List bytes) {
  final doc = fused.convert(bytes) as Map<String, dynamic>;
  var sum = 0.0;
  var count = 0;
  for (final f in doc['features'] as List<dynamic>) {
    final coords =
        ((f as Map)['geometry'] as Map)['coordinates'] as List<dynamic>;
    for (final poly in coords) {
      for (final pt in poly as List<dynamic>) {
        final pair = pt as List<dynamic>;
        sum += (pair[0] as num).toDouble() + (pair[1] as num).toDouble();
        count++;
      }
    }
  }
  return count ^ sum.toInt();
}

int _twitterReader(KochReader r, Uint8List bytes) {
  r.reset(bytes);
  var acc = 0;
  r.beginObject();
  for (String? k; (k = r.nextKey()) != null;) {
    if (k == 'statuses') {
      r.beginArray();
      while (r.nextElement()) {
        r.beginObject();
        for (String? sk; (sk = r.nextKey()) != null;) {
          switch (sk) {
            case 'id':
              acc ^= r.readInt();
            case 'retweet_count':
              acc += r.readInt();
            case 'user':
              r.beginObject();
              for (String? uk; (uk = r.nextKey()) != null;) {
                if (uk == 'screen_name') {
                  acc += r.readString().length;
                } else {
                  r.skipValue();
                }
              }
            default:
              r.skipValue();
          }
        }
      }
    } else {
      r.skipValue();
    }
  }
  r.expectEnd();
  return acc;
}

int _twitterStd(Converter<List<int>, Object?> fused, Uint8List bytes) {
  final doc = fused.convert(bytes) as Map<String, dynamic>;
  var acc = 0;
  for (final s in doc['statuses'] as List<dynamic>) {
    final m = s as Map<String, dynamic>;
    acc ^= m['id'] as int;
    acc += m['retweet_count'] as int;
    acc += ((m['user'] as Map<String, dynamic>)['screen_name'] as String).length;
  }
  return acc;
}

int _githubEventsReader(KochReader r, Uint8List bytes) {
  r.reset(bytes);
  var acc = 0;
  r.beginArray();
  while (r.nextElement()) {
    r.beginObject();
    for (String? k; (k = r.nextKey()) != null;) {
      switch (k) {
        case 'id':
          acc += r.readString().length;
        case 'type':
          acc += r.readString().length;
        case 'actor':
          r.beginObject();
          for (String? ak; (ak = r.nextKey()) != null;) {
            if (ak == 'login') {
              acc += r.readString().length;
            } else {
              r.skipValue();
            }
          }
        default:
          r.skipValue();
      }
    }
  }
  r.expectEnd();
  return acc;
}

int _githubEventsStd(Converter<List<int>, Object?> fused, Uint8List bytes) {
  final list = fused.convert(bytes) as List<dynamic>;
  var acc = 0;
  for (final item in list) {
    final m = item as Map<String, dynamic>;
    acc += (m['id'] as String).length;
    acc += (m['type'] as String).length;
    acc += ((m['actor'] as Map<String, dynamic>)['login'] as String).length;
  }
  return acc;
}

void main() {
  final fused = utf8.decoder.fuse(json.decoder);
  final reader = KochReader();

  print('On-Demand KochReader (zero-Map) vs dart:convert (MB/s, higher is better)\n');
  print(
    '${'Workload'.padRight(34)}'
    '${'Size'.padLeft(9)}'
    '${'KochReader'.padLeft(13)}'
    '${'fused+read'.padLeft(13)}'
    '${'Speedup'.padLeft(10)}',
  );
  print('-' * 79);

  void run(
    String label,
    String path,
    int Function(KochReader, Uint8List) onDemand,
    int Function(Converter<List<int>, Object?>, Uint8List) std,
  ) {
    final file = File(path);
    if (!file.existsSync()) return;
    final bytes = file.readAsBytesSync();
    final a = onDemand(reader, bytes);
    final b = std(fused, bytes);
    if (a != b) {
      throw StateError('Mismatch on $label: reader=$a vs std=$b');
    }
    final rMb = _measureMbPerSec(bytes.length, () => onDemand(reader, bytes));
    final sMb = _measureMbPerSec(bytes.length, () => std(fused, bytes));
    final size = bytes.length >= 1024 * 1024
        ? '${(bytes.length / (1024 * 1024)).toStringAsFixed(2)} MB'
        : '${(bytes.length / 1024).toStringAsFixed(1)} KB';
    print(
      '${label.padRight(34)}'
      '${size.padLeft(9)}'
      '${rMb.toStringAsFixed(1).padLeft(13)}'
      '${sMb.toStringAsFixed(1).padLeft(13)}'
      '${'${(rMb / sMb).toStringAsFixed(2)}x'.padLeft(10)}',
    );
  }

  run(
    'canada.json (sum all coords)',
    'benchmark/data/canada.json',
    _canadaReader,
    _canadaStd,
  );
  run(
    'twitter.json (id+user+retweets)',
    'benchmark/data/twitter.json',
    _twitterReader,
    _twitterStd,
  );
  run(
    'large-file.json (id+type+login)',
    'benchmark/data/large-file.json',
    _githubEventsReader,
    _githubEventsStd,
  );

  if (_sink == 0x7fffffff) print(_sink);
}
