import 'dart:convert';
import 'dart:typed_data';

import 'package:koch/koch.dart';

import 'corpus.dart';

// Prevent AOT dead-code elimination while keeping overhead negligible.
int _sink = 0;

int _touch(Object? value) {
  if (value is Map) return value.length;
  if (value is List) return value.length;
  return value.hashCode;
}

double _measureMbPerSec(
  int byteLength,
  Object? Function() fn, {
  int warmupMs = 200,
  int measureMs = 800,
  int minIterations = 3,
}) {
  _sink ^= _touch(fn());
  final warmupSw = Stopwatch()..start();
  while (warmupSw.elapsedMilliseconds < warmupMs) {
    _sink ^= _touch(fn());
  }

  var iterations = 0;
  final sw = Stopwatch()..start();
  while (iterations < minIterations || sw.elapsedMilliseconds < measureMs) {
    _sink ^= _touch(fn());
    iterations++;
  }
  sw.stop();

  final seconds = sw.elapsedMicroseconds / 1e6;
  final totalMb = (iterations * byteLength) / (1024 * 1024);
  return totalMb / seconds;
}

String _formatSize(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  return '${(bytes / 1024).toStringAsFixed(1)} KB';
}

void main() {
  final corpus = buildBenchmarkCorpus();
  final fusedDecoder = utf8.decoder.fuse(json.decoder);
  final koch = KochDecoder();

  print('Benchmark: koch vs dart:convert (MB/s, higher is better)\n');
  print(
    '${'Payload'.padRight(24)}'
    '${'Size'.padLeft(9)}'
    '${'koch(B)'.padLeft(10)}'
    '${'fused'.padLeft(10)}'
    '${'B ratio'.padLeft(9)}'
    '${'koch(S)'.padLeft(10)}'
    '${'json(S)'.padLeft(10)}'
    '${'S ratio'.padLeft(9)}',
  );
  print('-' * 91);

  for (final p in corpus) {
    final Uint8List bytes = p.utf8Bytes;
    final String str = p.jsonString;

    final kochMb = _measureMbPerSec(p.byteLength, () => koch.decodeBytes(bytes));
    final fusedMb = _measureMbPerSec(
      p.byteLength,
      () => fusedDecoder.convert(bytes),
    );
    final kochStrMb = _measureMbPerSec(
      p.byteLength,
      () => koch.decodeString(str),
    );
    final strMb = _measureMbPerSec(p.byteLength, () => jsonDecode(str));
    final bRatio = kochMb / fusedMb;
    final sRatio = kochStrMb / strMb;

    print(
      '${p.name.padRight(24)}'
      '${_formatSize(p.byteLength).padLeft(9)}'
      '${kochMb.toStringAsFixed(1).padLeft(10)}'
      '${fusedMb.toStringAsFixed(1).padLeft(10)}'
      '${'${bRatio.toStringAsFixed(2)}x'.padLeft(9)}'
      '${kochStrMb.toStringAsFixed(1).padLeft(10)}'
      '${strMb.toStringAsFixed(1).padLeft(10)}'
      '${'${sRatio.toStringAsFixed(2)}x'.padLeft(9)}',
    );
  }

  if (_sink == 0x7fffffff) print(_sink);
}
