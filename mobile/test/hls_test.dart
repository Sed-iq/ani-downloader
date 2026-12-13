// The segment downloader against a local server: order, PNG-disguised segments,
// retries, and resuming a stopped download.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kotodl/hls.dart';

const png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 0x49, 0x45, 0x4E, 0x44, 9, 9, 9, 9];

void main() {
  late HttpServer server;
  late Directory dir;
  final hits = <String, int>{};
  var failFirst = <String>{};
  var gate = <String, Future<void>>{}; // segment -> held until completed

  Uint8List segment(int i) => Uint8List.fromList(List.filled(1000 + i, 0x40 + i));

  // Three TS packets' worth, the second (the PAT) without its 6 header bytes.
  final damaged = [
    0x47, ...List.filled(187, 1), //
    0xB0, 0x0D, ...List.filled(180, 2),
    0x47, ...List.filled(187, 3),
  ];

  setUp(() async {
    hits.clear();
    failFirst = {};
    gate = {};
    dir = await Directory.systemTemp.createTemp('kotodl_hls');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      hits[path] = (hits[path] ?? 0) + 1;
      if (request.headers.value('referer') != 'https://ref/') {
        request.response.statusCode = 403;
      } else if (path == '/master.m3u8') {
        request.response.write(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1,RESOLUTION=1x360\nlow.m3u8\n'
          '#EXT-X-STREAM-INF:BANDWIDTH=9,RESOLUTION=1x720\nmedia.m3u8\n',
        );
      } else if (path == '/media.m3u8') {
        request.response.write('#EXTM3U\n${[for (var i = 0; i < 20; i++) '#EXTINF:1,\nseg-$i.ts'].join('\n')}\n');
      } else if (path == '/audio.m3u8') {
        request.response.write('#EXTM3U\n#EXTINF:1,\nseg-30.ts\n#EXTINF:1,\nseg-31.ts\n');
      } else if (path == '/damaged.m3u8') {
        request.response.write('#EXTM3U\n#EXTINF:1,\npat.ts\n');
      } else if (path == '/pat.ts') {
        request.response.add(damaged);
      } else if (path.startsWith('/seg-')) {
        final i = int.parse(path.substring(5, path.length - 3));
        await gate[path];
        if (failFirst.remove(path)) {
          request.response.statusCode = 500;
        } else {
          if (i == 3) request.response.add(png); // a segment disguised as an image
          request.response.add(segment(i));
        }
      } else {
        request.response.statusCode = 404;
      }
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await dir.delete(recursive: true);
  });

  String url(String path) => 'http://127.0.0.1:${server.port}$path';
  Future<String> copyRemux(String ts, String dest, String? audio) async {
    await File(ts).copy(dest);
    if (audio != null) await File(dest).writeAsBytes(await File(audio).readAsBytes(), mode: FileMode.append);
    return dest;
  }

  final whole = [for (var i = 0; i < 20; i++) ...List.filled(1000 + i, 0x40 + i)];

  test('downloads the tallest variant in order', () async {
    final dest = '${dir.path}/ep.mp4';
    final seen = <int>[];
    failFirst = {'/seg-5.ts'}; // one transient error is retried
    final saved = await download(
      url('/master.m3u8'),
      'https://ref/',
      dest,
      remux: copyRemux,
      progress: (done, total, _) => seen.add(done),
    );
    expect(saved, dest);
    expect(File(dest).readAsBytesSync(), whole);
    expect(seen, [for (var i = 1; i <= 20; i++) i]);
    expect(hits['/low.m3u8'], isNull);
    expect(hits['/seg-5.ts'], 2);
    expect(File('$dest.part.ts').existsSync(), isFalse);
    expect(File('$dest.part.ts.done').existsSync(), isFalse);
  });

  test('separate audio is fetched after the video, then muxed', () async {
    final dest = '${dir.path}/ep.mp4';
    final seen = <(int, int)>[];
    var muxedAt = -1;
    await download(
      url('/media.m3u8'),
      'https://ref/',
      dest,
      audioUrl: url('/audio.m3u8'),
      remux: copyRemux,
      progress: (done, total, _) => seen.add((done, total)),
      muxing: () => muxedAt = seen.length,
    );
    expect(File(dest).readAsBytesSync(), [...whole, ...segment(30), ...segment(31)]);
    expect(seen.last, (22, 22));
    expect(muxedAt, 22, reason: 'only once both are complete');
    expect(dir.listSync().map((f) => f.path), [dest]);
  });

  test("a cut-off program table gets its packet header back", () async {
    final dest = '${dir.path}/ep.mp4';
    await download(url('/damaged.m3u8'), 'https://ref/', dest, remux: copyRemux);
    final saved = File(dest).readAsBytesSync();
    expect(saved.length, damaged.length + 6);
    expect([for (var i = 0; i < 3; i++) saved[i * 188]], [0x47, 0x47, 0x47]);
    expect(saved.sublist(188, 196), [0x47, 0x40, 0x00, 0x10, 0x00, 0x00, 0xB0, 0x0D]);
  });

  test('a stopped download resumes where it left off', () async {
    final dest = '${dir.path}/ep.mp4';
    final cancel = CancelToken();
    gate = {'/seg-10.ts': Future.delayed(const Duration(milliseconds: 300))};
    await expectLater(
      download(
        url('/media.m3u8'),
        'https://ref/',
        dest,
        remux: copyRemux,
        cancel: cancel,
        workers: 2,
        progress: (done, _, _) {
          if (done == 10) cancel.set();
        },
      ),
      throwsA(isA<Cancelled>()),
    );
    expect(File(dest).existsSync(), isFalse);
    expect(File('$dest.part.ts.done').readAsStringSync().split(' ').first, '10');

    hits.clear();
    gate = {};
    await download(url('/media.m3u8'), 'https://ref/', dest, remux: copyRemux);
    expect(File(dest).readAsBytesSync(), whole);
    expect(hits.keys.where((k) => k.startsWith('/seg-')).length, 10, reason: 'only the missing half is fetched');
  });

  test('a segment that keeps failing fails the download', () async {
    failFirst = {'/seg-2.ts'};
    final flaky = download(url('/media.m3u8'), 'https://ref/', '${dir.path}/ep.mp4', remux: copyRemux, retries: 1);
    await expectLater(flaky, throwsA(anything));
  });
}
