import 'dart:convert';
import 'dart:typed_data';

import 'package:koch/koch.dart';

import 'corpus.dart';

int _sink = 0;

double _measureMbPerSec(
  int outputBytes,
  List<int> Function() fn, {
  int warmupMs = 200,
  int measureMs = 800,
  int minIterations = 3,
}) {
  _sink ^= fn().length;
  final warm = Stopwatch()..start();
  while (warm.elapsedMilliseconds < warmupMs) {
    _sink ^= fn().length;
  }
  var iters = 0;
  final sw = Stopwatch()..start();
  while (iters < minIterations || sw.elapsedMilliseconds < measureMs) {
    _sink ^= fn().length;
    iters++;
  }
  sw.stop();
  return (iters * outputBytes) / (1024 * 1024) / (sw.elapsedMicroseconds / 1e6);
}

String _formatSize(int bytes) {
  if (bytes >= 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }
  return '${(bytes / 1024).toStringAsFixed(1)} KB';
}

void main() {
  final corpus = buildBenchmarkCorpus();
  final stdFusedEnc = json.encoder.fuse(utf8.encoder);
  final stdUtf8Enc = JsonUtf8Encoder();
  final kochEnc = KochEncoder();

  print('Encoder benchmark: KochEncoder vs dart:convert (MB/s, higher is better)\n');
  print(
    '${'Payload'.padRight(24)}'
    '${'OutSize'.padLeft(9)}'
    '${'KochEnc'.padLeft(10)}'
    '${'JsonUtf8'.padLeft(10)}'
    '${'vs Utf8'.padLeft(9)}'
    '${'fusedEnc'.padLeft(10)}'
    '${'vs fused'.padLeft(9)}',
  );
  print('-' * 81);

  for (final p in corpus) {
    final obj = kochDecodeBytes(p.utf8Bytes);
    final Uint8List out = kochEnc.convert(obj);
    final outLen = out.length;

    final kochMb = _measureMbPerSec(outLen, () => kochEnc.convert(obj));
    final utf8EncMb = _measureMbPerSec(outLen, () => stdUtf8Enc.convert(obj));
    final fusedEncMb = _measureMbPerSec(outLen, () => stdFusedEnc.convert(obj));

    print(
      '${p.name.padRight(24)}'
      '${_formatSize(outLen).padLeft(9)}'
      '${kochMb.toStringAsFixed(1).padLeft(10)}'
      '${utf8EncMb.toStringAsFixed(1).padLeft(10)}'
      '${'${(kochMb / utf8EncMb).toStringAsFixed(2)}x'.padLeft(9)}'
      '${fusedEncMb.toStringAsFixed(1).padLeft(10)}'
      '${'${(kochMb / fusedEncMb).toStringAsFixed(2)}x'.padLeft(9)}',
    );
  }

  if (_sink == 0x7fffffff) print(_sink);
}
