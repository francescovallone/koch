import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:koch/koch.dart';

// Multi-isolate AOT benchmark measuring:
// 1. Single 25 MB file (large-file.json) split at top-level array boundaries
//    across N persistent worker isolates (both eager DOM and On-Demand KochReader).
// 2. Concurrent multi-isolate server throughput (N workers decoding/encoding
//    in parallel, e.g. multi-isolate HTTP workers).

enum _Op { stdDecode, kochDecode, kochReader, stdEncode, kochEncode }

final class _Job {
  const _Job(this.op, this.bytes, this.repeat, this.replyPort);

  final _Op op;
  final Uint8List bytes;
  final int repeat;
  final SendPort replyPort;
}

Future<void> _workerMain(SendPort initPort) async {
  final inbox = ReceivePort();
  initPort.send(inbox.sendPort);

  final stdFused = utf8.decoder.fuse(json.decoder);
  final stdEnc = JsonUtf8Encoder();
  final kochDec = KochDecoder();
  final kochEnc = KochEncoder();
  final reader = KochReader();
  Object? cachedObj;
  int cachedLen = -1;

  await for (final msg in inbox) {
    if (msg == null) {
      inbox.close();
      return;
    }
    final job = msg as _Job;
    var acc = 0;

    switch (job.op) {
      case _Op.stdDecode:
        for (var i = 0; i < job.repeat; i++) {
          final v = stdFused.convert(job.bytes);
          acc += v is List ? v.length : (v is Map ? v.length : 1);
        }
      case _Op.kochDecode:
        for (var i = 0; i < job.repeat; i++) {
          final v = kochDec.decodeBytes(job.bytes);
          acc += v is List ? v.length : (v is Map ? v.length : 1);
        }
      case _Op.kochReader:
        for (var i = 0; i < job.repeat; i++) {
          acc += _extractGithubEvents(reader, job.bytes);
        }
      case _Op.stdEncode:
        if (cachedLen != job.bytes.length) {
          cachedObj = kochDec.decodeBytes(job.bytes);
          cachedLen = job.bytes.length;
        }
        for (var i = 0; i < job.repeat; i++) {
          acc += stdEnc.convert(cachedObj).length;
        }
      case _Op.kochEncode:
        if (cachedLen != job.bytes.length) {
          cachedObj = kochDec.decodeBytes(job.bytes);
          cachedLen = job.bytes.length;
        }
        for (var i = 0; i < job.repeat; i++) {
          acc += kochEnc.convert(cachedObj).length;
        }
    }

    job.replyPort.send(acc);
  }
}

int _extractGithubEvents(KochReader r, Uint8List bytes) {
  r.reset(bytes);
  var count = 0;
  r.beginArray();
  while (r.nextElement()) {
    r.beginObject();
    for (String? k; (k = r.nextKey()) != null;) {
      switch (k) {
        case 'id':
          count += r.readString().length;
        case 'type':
          count += r.readString().length;
        case 'actor':
          r.beginObject();
          for (String? ak; (ak = r.nextKey()) != null;) {
            if (ak == 'login') {
              count += r.readString().length;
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
  return count;
}

/// Splits a top-level JSON array `[elem0, elem1, ...]` into [parts] valid
/// JSON array chunks at element boundaries (depth == 1 commas outside strings).
List<Uint8List> _splitTopLevelArray(Uint8List bytes, int parts) {
  final len = bytes.length;
  var start = 0;
  while (start < len && bytes[start] <= 0x20) {
    start++;
  }
  if (start >= len || bytes[start] != 0x5B) {
    throw const FormatException('Expected top-level JSON array');
  }
  var end = len - 1;
  while (end > start && bytes[end] <= 0x20) {
    end--;
  }
  if (bytes[end] != 0x5D) {
    throw const FormatException('Expected closing "]"');
  }

  final innerStart = start + 1;
  final innerEnd = end;
  final targetStep = (innerEnd - innerStart) ~/ parts;

  final boundaries = <int>[innerStart];
  var depth = 0;
  var inString = false;
  var nextCut = innerStart + targetStep;

  for (var i = innerStart; i < innerEnd && boundaries.length < parts; i++) {
    final b = bytes[i];
    if (inString) {
      if (b == 0x5C) {
        i++; // skip escaped byte
      } else if (b == 0x22) {
        inString = false;
      }
      continue;
    }
    if (b == 0x22) {
      inString = true;
    } else if (b == 0x7B || b == 0x5B) {
      depth++;
    } else if (b == 0x7D || b == 0x5D) {
      depth--;
    } else if (b == 0x2C && depth == 0 && i >= nextCut) {
      boundaries.add(i); // comma index
      nextCut = i + targetStep;
    }
  }
  boundaries.add(innerEnd);

  final chunks = <Uint8List>[];
  for (var c = 0; c < boundaries.length - 1; c++) {
    final sliceStart = c == 0 ? boundaries[c] : boundaries[c] + 1;
    final sliceEnd = boundaries[c + 1];
    final chunkLen = sliceEnd - sliceStart;
    final out = Uint8List(chunkLen + 2);
    out[0] = 0x5B; // '['
    out.setRange(1, 1 + chunkLen, bytes, sliceStart);
    out[chunkLen + 1] = 0x5D; // ']'
    chunks.add(out);
  }
  return chunks;
}

final class _WorkerPool {
  _WorkerPool._(this._ports, this._isolates);

  final List<SendPort> _ports;
  final List<Isolate> _isolates;

  int get size => _ports.length;

  static Future<_WorkerPool> spawn(int count) async {
    final ports = <SendPort>[];
    final isolates = <Isolate>[];
    for (var i = 0; i < count; i++) {
      final rp = ReceivePort();
      final iso = await Isolate.spawn(_workerMain, rp.sendPort);
      ports.add(await rp.first as SendPort);
      rp.close();
      isolates.add(iso);
    }
    return _WorkerPool._(ports, isolates);
  }

  Future<int> runChunks(_Op op, List<Uint8List> chunks, int repeat) async {
    final futures = <Future<int>>[];
    for (var i = 0; i < chunks.length; i++) {
      final rp = ReceivePort();
      _ports[i % _ports.length].send(_Job(op, chunks[i], repeat, rp.sendPort));
      futures.add(rp.first.then((v) {
        rp.close();
        return v as int;
      }));
    }
    final results = await Future.wait(futures);
    var total = 0;
    for (final r in results) {
      total += r;
    }
    return total;
  }

  Future<int> runReplicated(_Op op, Uint8List bytes, int repeatPerWorker) async {
    final futures = <Future<int>>[];
    for (var i = 0; i < _ports.length; i++) {
      final rp = ReceivePort();
      _ports[i].send(_Job(op, bytes, repeatPerWorker, rp.sendPort));
      futures.add(rp.first.then((v) {
        rp.close();
        return v as int;
      }));
    }
    final results = await Future.wait(futures);
    var total = 0;
    for (final r in results) {
      total += r;
    }
    return total;
  }

  void close() {
    for (final p in _ports) {
      p.send(null);
    }
    for (final iso in _isolates) {
      iso.kill(priority: Isolate.beforeNextEvent);
    }
  }
}

Future<double> _measureAsyncMbPerSec(
  int bytesPerRun,
  Future<int> Function() fn, {
  int minRuns = 3,
  int measureMs = 1000,
}) async {
  // Warm up
  await fn();
  var runs = 0;
  final sw = Stopwatch()..start();
  while (runs < minRuns || sw.elapsedMilliseconds < measureMs) {
    await fn();
    runs++;
  }
  sw.stop();
  return (runs * bytesPerRun) / (1024 * 1024) / (sw.elapsedMicroseconds / 1e6);
}

Future<void> main() async {
  final cores = Platform.numberOfProcessors;
  final workers = cores;
  print('Multi-Isolate Benchmark (CPU logical cores: $cores, workers: $workers)\n');

  final pool = await _WorkerPool.spawn(workers);
  try {
    // --- Part 1: Single 25 MB file parallel split ---
    final largeFile = File('benchmark/data/large-file.json');
    if (largeFile.existsSync()) {
      final bytes = largeFile.readAsBytesSync();
      final splitSw = Stopwatch()..start();
      final chunks = _splitTopLevelArray(bytes, workers);
      splitSw.stop();

      // Verify split preserves exact element count and extracted checksum.
      final singleCount = await pool.runChunks(_Op.kochDecode, [bytes], 1);
      final parallelCount = await pool.runChunks(_Op.kochDecode, chunks, 1);
      if (singleCount != parallelCount) {
        throw StateError('Count mismatch: $singleCount vs $parallelCount');
      }
      final singleReader = await pool.runChunks(_Op.kochReader, [bytes], 1);
      final parallelReader = await pool.runChunks(_Op.kochReader, chunks, 1);
      if (singleReader != parallelReader) {
        throw StateError('Reader mismatch: $singleReader vs $parallelReader');
      }

      print(
        '=== 1. Single 24.93 MB File Parallel Split (large-file.json, '
        '${chunks.length} chunks, split time: ${splitSw.elapsedMilliseconds} ms) ===',
      );
      print(
        '${'Mode'.padRight(38)}'
        '${'Throughput'.padLeft(14)}'
        '${'vs 1-core std'.padLeft(15)}',
      );
      print('-' * 67);

      final std1 = await _measureAsyncMbPerSec(
        bytes.length,
        () => pool.runChunks(_Op.stdDecode, [bytes], 1),
      );
      final koch1 = await _measureAsyncMbPerSec(
        bytes.length,
        () => pool.runChunks(_Op.kochDecode, [bytes], 1),
      );
      final kochN = await _measureAsyncMbPerSec(
        bytes.length,
        () => pool.runChunks(_Op.kochDecode, chunks, 1),
      );
      final kochNWithSplit = await _measureAsyncMbPerSec(
        bytes.length,
        () {
          final c = _splitTopLevelArray(bytes, workers);
          return pool.runChunks(_Op.kochDecode, c, 1);
        },
      );
      final reader1 = await _measureAsyncMbPerSec(
        bytes.length,
        () => pool.runChunks(_Op.kochReader, [bytes], 1),
      );
      final readerN = await _measureAsyncMbPerSec(
        bytes.length,
        () => pool.runChunks(_Op.kochReader, chunks, 1),
      );

      void row(String label, double mb) {
        print(
          '${label.padRight(38)}'
          '${'${mb.toStringAsFixed(1)} MB/s'.padLeft(14)}'
          '${'${(mb / std1).toStringAsFixed(2)}x'.padLeft(15)}',
        );
      }

      row('dart:convert fused (1 isolate)', std1);
      row('koch.decoder eager (1 isolate)', koch1);
      row('koch.decoder eager ($workers isolates)', kochN);
      row('koch.decoder ($workers iso + live split)', kochNWithSplit);
      row('KochReader On-Demand (1 isolate)', reader1);
      row('KochReader On-Demand ($workers isolates)', readerN);
      print('');
    }

    // --- Part 2: Concurrent Server Throughput (N workers in parallel) ---
    print('=== 2. Multi-Isolate Server Throughput ($workers concurrent workers, MB/s) ===');
    print(
      '${'Dataset'.padRight(22)}'
      '${'fused($workers)'.padLeft(11)}'
      '${'koch($workers)'.padLeft(11)}'
      '${'Dec ratio'.padLeft(11)}'
      '${'StdEnc($workers)'.padLeft(12)}'
      '${'KochEnc($workers)'.padLeft(13)}'
      '${'Enc ratio'.padLeft(11)}',
    );
    print('-' * 91);

    for (final name in [
      'twitter.json',
      'citm_catalog.json',
      'canada.json',
      'gsoc-2018.json',
      'large-file.json',
    ]) {
      final file = File('benchmark/data/$name');
      if (!file.existsSync()) continue;
      final bytes = file.readAsBytesSync();
      final repeat = bytes.length > 10 * 1024 * 1024 ? 1 : 4;
      final totalBytes = bytes.length * workers * repeat;

      final stdDecMb = await _measureAsyncMbPerSec(
        totalBytes,
        () => pool.runReplicated(_Op.stdDecode, bytes, repeat),
        minRuns: 2,
        measureMs: 800,
      );
      final kochDecMb = await _measureAsyncMbPerSec(
        totalBytes,
        () => pool.runReplicated(_Op.kochDecode, bytes, repeat),
        minRuns: 2,
        measureMs: 800,
      );

      final outLen = kochEncodeBytes(kochDecodeBytes(bytes)).length;
      final encTotalBytes = outLen * workers * repeat;
      final stdEncMb = await _measureAsyncMbPerSec(
        encTotalBytes,
        () => pool.runReplicated(_Op.stdEncode, bytes, repeat),
        minRuns: 2,
        measureMs: 800,
      );
      final kochEncMb = await _measureAsyncMbPerSec(
        encTotalBytes,
        () => pool.runReplicated(_Op.kochEncode, bytes, repeat),
        minRuns: 2,
        measureMs: 800,
      );

      print(
        '${name.padRight(22)}'
        '${stdDecMb.toStringAsFixed(1).padLeft(11)}'
        '${kochDecMb.toStringAsFixed(1).padLeft(11)}'
        '${'${(kochDecMb / stdDecMb).toStringAsFixed(2)}x'.padLeft(11)}'
        '${stdEncMb.toStringAsFixed(1).padLeft(12)}'
        '${kochEncMb.toStringAsFixed(1).padLeft(13)}'
        '${'${(kochEncMb / stdEncMb).toStringAsFixed(2)}x'.padLeft(11)}',
      );
    }
  } finally {
    pool.close();
  }
}
