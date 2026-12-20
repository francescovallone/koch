import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

final class BenchmarkPayload {
  const BenchmarkPayload(this.name, this.jsonString, this.utf8Bytes);

  final String name;
  final String jsonString;
  final Uint8List utf8Bytes;

  int get byteLength => utf8Bytes.length;
}

List<BenchmarkPayload> buildBenchmarkCorpus({String dataDir = 'benchmark/data'}) {
  final payloads = <BenchmarkPayload>[
    _payload('small_rest_1kb', _smallRestPayload()),
    _payload('unicode_escapes_300kb', _unicodeEscapesPayload(1200)),
  ];

  final dir = Directory(dataDir);
  if (dir.existsSync()) {
    final files = dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.json'))
        .toList()
      ..sort((a, b) => a.lengthSync().compareTo(b.lengthSync()));

    for (final file in files) {
      final bytes = file.readAsBytesSync();
      final name = file.uri.pathSegments.last;
      payloads.add(BenchmarkPayload(name, utf8.decode(bytes), bytes));
    }
  } else {
    // Fallback synthetic payloads if real datasets haven't been downloaded.
    payloads.addAll([
      _payload('api_array_500kb', _apiArrayPayload(2500)),
      _payload('api_array_pretty_650kb', _prettyPrint(_apiArrayPayload(2500))),
      _payload('geojson_floats_500kb', _geoJsonFloatsPayload(16000)),
    ]);
  }

  return payloads;
}

BenchmarkPayload _payload(String name, String text) {
  final bytes = Uint8List.fromList(utf8.encode(text));
  // Sanity-check every generated fixture is valid RFC 8259 JSON.
  assert(() {
    utf8.decoder.fuse(json.decoder).convert(bytes);
    return true;
  }());
  return BenchmarkPayload(name, text, bytes);
}

String _prettyPrint(String compact) {
  return const JsonEncoder.withIndent('  ').convert(jsonDecode(compact));
}

String _smallRestPayload() {
  return jsonEncode({
    'status': 'ok',
    'request_id': 'req_01J9XK2M8N4P6Q7R8S9T0V1W2X',
    'timestamp': 1766100000123,
    'user': {
      'id': 482910,
      'username': 'serinus_dev',
      'email': 'dev@serinus.example',
      'verified': true,
      'roles': ['admin', 'maintainer', 'billing'],
      'quota': {'requests': 125000, 'used': 41892, 'ratio': 0.335136},
    },
    'items': [
      {'id': 1, 'sku': 'KCH-001', 'price': 19.99, 'qty': 2, 'active': true},
      {'id': 2, 'sku': 'KCH-002', 'price': 149.5, 'qty': 1, 'active': true},
      {'id': 3, 'sku': 'KCH-003', 'price': 0.75, 'qty': 10, 'active': false},
    ],
    'meta': {'next_cursor': null, 'latency_ms': 4.281},
  });
}

String _apiArrayPayload(int count) {
  final sb = StringBuffer('{"total":$count,"items":[');
  for (var i = 0; i < count; i++) {
    if (i > 0) sb.write(',');
    sb.write(
      '{"id":${100000 + i},'
      '"type":"event_record",'
      '"user_id":${i % 500},'
      '"status":"${i.isEven ? 'completed' : 'pending'}",'
      '"created_at":"2026-12-19T00:${(i % 60).toString().padLeft(2, '0')}:00Z",'
      '"amount":${(i % 997) + 0.25},'
      '"retries":${i % 5},'
      '"archived":${i % 7 == 0},'
      '"note":${i % 3 == 0 ? 'null' : '"order_ref_$i"'}}',
    );
  }
  sb.write(']}');
  return sb.toString();
}

String _geoJsonFloatsPayload(int points) {
  final sb = StringBuffer(
    '{"type":"FeatureCollection","features":[{"type":"Feature",'
    '"properties":{"name":"Canada-Like Polygon"},'
    '"geometry":{"type":"Polygon","coordinates":[[',
  );
  for (var i = 0; i < points; i++) {
    if (i > 0) sb.write(',');
    final lon = (-140.0 + (i % 8000) * 0.01125).toStringAsFixed(6);
    final lat = (42.0 + (i % 4000) * 0.00975).toStringAsFixed(6);
    sb.write('[$lon,$lat]');
  }
  sb.write(']]}}]}');
  return sb.toString();
}

String _unicodeEscapesPayload(int count) {
  final sb = StringBuffer('{"messages":[');
  for (var i = 0; i < count; i++) {
    if (i > 0) sb.write(',');
    sb.write(
      '{"id":$i,'
      '"author":"Matteo \\"Koch\\" Rossi",'
      '"text":"Line 1\\nLine 2\\tCaf\\u00e9 \\u20ac 42 \\ud83d\\ude80 — 日本語テキスト — Привет мир #$i",'
      '"path":"C:\\\\Users\\\\dev\\\\project\\\\file_$i.json"}',
    );
  }
  sb.write(']}');
  return sb.toString();
}
