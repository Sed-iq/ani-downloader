// The size estimate, and two anime downloading at once, against a local stand-in for the site.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kotodl/hls.dart' show CancelToken;
import 'package:kotodl/site.dart';
import 'package:kotodl/state.dart';

const segments = 10, segmentSize = 1000;

Future<HttpServer> serve() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final base = 'http://127.0.0.1:${server.port}';
  server.listen((request) async {
    final response = request.response;
    switch (request.uri.path) {
      case '/ajax/server/list':
        response.write(jsonEncode({'result': '<div class="type" data-type="dub"><li data-link-id="1">A</li></div>'}));
      case '/ajax/server':
        response.write(
          jsonEncode({
            'result': {'url': '$base/embed'},
          }),
        );
      case '/embed':
        response.write('<div id="megaplay-player" data-id="7"></div><script src="/e1-player.js"></script>');
      case '/stream/getSourcesNew':
        response.write(
          jsonEncode({
            'sources': {'file': '$base/index.m3u8'},
          }),
        );
      case '/index.m3u8':
        response.write('#EXTM3U\n${[for (var i = 0; i < segments; i++) '#EXTINF:2,\ns$i.ts'].join('\n')}\n');
      default:
        if (request.headers.value('range') != null) {
          response
            ..statusCode = 206
            ..headers.set('content-range', 'bytes 0-0/$segmentSize')
            ..add([0]);
        } else {
          response.add(List.filled(segmentSize, 1));
        }
    }
    await response.close();
  });
  return server;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late Directory storage;
  final calls = <String>[];

  setUp(() async {
    HttpOverrides.global = null; // the test binding refuses real requests otherwise
    server = await serve();
    storage = await Directory.systemTemp.createTemp('kotodl');
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('kotodl/native'),
      (call) async {
        if (call.method == 'storageRoot') return storage.path;
        if (call.method == 'remux') {
          await File(call.arguments['src'] as String).copy(call.arguments['dest'] as String);
        }
        if (call.method.startsWith('service') && call.method != 'serviceUpdate') calls.add(call.method);
        return null;
      },
    );
  });

  tearDown(() async {
    await server.close(force: true);
    await storage.delete(recursive: true);
  });

  Anime anime(String title) => Anime(
    title: title,
    poster: null,
    domain: 'http://127.0.0.1:${server.port}',
    episodes: [for (var n = 1; n <= 3; n++) Episode(num: '$n', title: '', ids: '$n', dub: true)],
  );

  test('the estimate scales sampled segments up to the whole episode', () async {
    final site = Anikoto();
    final show = anime('Show');
    expect(await site.episodeSize(show, show.episodes.first, 0), (segments * segmentSize * mp4Share).round());
  });

  test('two anime download side by side under one notification service', () async {
    final site = Anikoto(), downloads = Downloads();
    final a = downloads.batch(site, anime('One'), '${mirrors.first}/watch/one/ep-1');
    final b = downloads.batch(site, anime('Two'), '${mirrors.first}/watch/two/ep-1');
    final both = Future.wait([a.start(0), b.start(0)]);
    expect(downloads.running, hasLength(2));
    expect(
      downloads.batch(site, anime('One'), 'https://anikoto.cz/watch/one/ep-3'),
      same(a),
      reason: 'reopening an anime, even by another link, shows the batch already going',
    );
    await both;

    expect(a.message, '3 saved');
    expect(b.message, '3 saved');
    expect(a.rows.first.bytes, segments * segmentSize);
    expect(calls, ['serviceStart', 'serviceStop']);
    expect(downloads.started, hasLength(2));
    downloads.clearFinished();
    expect(downloads.started, isEmpty);
  });

  test('stopping a batch waiting for a slot leaves the others running', () async {
    final site = Anikoto(), downloads = Downloads();
    for (var i = 0; i < maxParallel; i++) {
      expect(await downloads.slots.acquire(CancelToken()), isTrue);
    }
    final a = downloads.batch(site, anime('One'), '/watch/one');
    final run = a.start(0);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    a.stop();
    await run;
    expect(a.message, contains('stopped'));
    expect(a.running, isFalse);
  });
}
