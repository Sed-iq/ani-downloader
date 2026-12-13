import 'package:flutter_test/flutter_test.dart';
import 'package:kotodl/m3u8.dart';
import 'package:kotodl/subtitles.dart';

void main() {
  test('WebVTT to SubRip', () {
    const vtt =
        'WEBVTT\r\n\r\nNOTE made by hand\r\n\r\n1\r\n00:01.500 --> 00:04.000 line:80%\r\n'
        '<v Light><i>I will</i> take</v>\r\nthis &amp; that\r\n\r\n01:02:03.004 --> 01:02:05.000\r\nLater\r\n';
    expect(
      vttToSrt(vtt),
      '1\n00:00:01,500 --> 00:00:04,000\n<i>I will</i> take\nthis & that\n\n'
      '2\n01:02:03,004 --> 01:02:05,000\nLater\n\n',
    );
  });

  test('audio playlists of a master', () {
    const master =
        '#EXTM3U\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",LANGUAGE="ja",URI="audio/ja/index.m3u8"\n'
        '#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aac",LANGUAGE="en",URI="audio/en/index.m3u8"\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=1,AUDIO="aac"\nvideo.m3u8\n';
    expect(parseAudio(master, Uri.parse('https://cdn/x/master.m3u8')), [
      (language: 'ja', url: 'https://cdn/x/audio/ja/index.m3u8'),
      (language: 'en', url: 'https://cdn/x/audio/en/index.m3u8'),
    ]);
  });
}
