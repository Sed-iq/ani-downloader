/// Download one HLS media playlist to an .mp4: parallel segments, in-order write, then remux.
/// A port of kotodl/hls.py.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'm3u8.dart';
import 'site.dart';

class Cancelled implements Exception {}

/// A cooperative stop flag, the counterpart of Python's threading.Event.
class CancelToken {
  final _done = Completer<void>();
  bool get isSet => _done.isCompleted;
  Future<void> get whenSet => _done.future;
  void set() {
    if (!_done.isCompleted) _done.complete();
  }

  /// Sleep [delay], waking early when cancelled. True if cancelled.
  Future<bool> wait(Duration delay) async {
    await Future.any([_done.future, Future<void>.delayed(delay)]);
    return isSet;
  }
}

const _pngSig = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]; // some CDNs disguise segments as images

/// Turns the finished `.ts` into [dest] (an .mp4), merging in the [audio] `.ts` when the
/// sound came separately. Returns the path actually written: a platform that can't remux may
/// keep the transport stream instead.
typedef Remux = Future<String> Function(String ts, String dest, String? audio);

/// Save the stream at [dest]. [progress] (done, total, bytes) is called after each segment,
/// bytes counting only what this run fetched. [audioUrl] is the sound's own playlist, if it
/// has one; its segments count in the same total. [muxing] is called once everything is
/// fetched. Returns the saved file's path.
///
/// A failed or stopped download leaves its `dest.part*.ts` behind, and the next call resumes it.
Future<String> download(
  String playlistUrl,
  String referer,
  String dest, {
  required Remux remux,
  String? audioUrl,
  void Function(int done, int total, int bytes)? progress,
  void Function()? muxing,
  CancelToken? cancel,
  int workers = 8,
  int retries = 8,
  Http? http,
}) async {
  final stop = cancel ?? CancelToken();
  final client = http ?? Http(timeout: const Duration(seconds: 60));
  final headers = {'referer': referer};

  Future<List<String>> segmentsOf(String playlist) async {
    var url = Uri.parse(playlist);
    var text = (await client.get(url, headers: headers)).body;
    final variants = parseMaster(text, url);
    if (variants.isNotEmpty) {
      url = Uri.parse(variants[variants.keys.reduce(max)]!);
      text = (await client.get(url, headers: headers)).body;
    }
    final media = parseMedia(text, url);
    if (media.encrypted) throw SiteError('Encrypted stream not supported');
    if (media.segments.isEmpty) throw SiteError('Empty playlist');
    return media.segments;
  }

  var finished = false; // set once a write loop ends, so stragglers in its window give up
  Future<Uint8List> fetch(String segment) async {
    Uint8List data;
    for (var attempt = 0; ; attempt++) {
      if (stop.isSet || finished) throw Cancelled();
      try {
        data = (await client.get(Uri.parse(segment), headers: headers)).bytes;
        break;
      } on Exception catch (e) {
        if (attempt == retries - 1) rethrow;
        // Back off, so a rate limit (429) gets time to lift instead of eating every retry.
        final wait = e is HttpError && (e.status == 429 || e.status == 503) ? 10 : min(1 << attempt, 30);
        if (await stop.wait(Duration(seconds: wait))) throw Cancelled();
      }
    }
    if (_indexOf(data, _pngSig, limit: 1) == 0) {
      final end = _indexOf(data, const [0x49, 0x45, 0x4E, 0x44]); // IEND
      if (end != -1) data = Uint8List.sublistView(data, end + 8); // 'IEND' + CRC
    }
    return _repairPat(data);
  }

  var done = 0, total = 0, size = 0;

  /// Append [segments] to [ts] in order, resuming what an earlier run saved.
  Future<void> save(List<String> segments, String ts) async {
    final mark = '$ts.done';
    final (start, offset) = await _resumePoint(ts, mark, segments.length);
    final queue = segments.sublist(start).iterator;
    final pending = Queue<Future<Uint8List>>();

    void submit() {
      if (queue.moveNext()) {
        final future = fetch(queue.current);
        future.ignore(); // errors surface when awaited in order; don't report them as unhandled
        pending.add(future);
      }
    }

    finished = false;
    for (var i = 0; i < workers * 2; i++) {
      submit(); // bounded window keeps memory flat
    }
    var saved = start;
    done += start;
    final out = await File(ts).open(mode: start > 0 ? FileMode.append : FileMode.write);
    try {
      await out.truncate(offset); // drop a segment half-written when the last run died
      await out.setPosition(offset);
      while (pending.isNotEmpty) {
        final data = await pending.removeFirst();
        if (stop.isSet) throw Cancelled();
        await out.writeFrom(data);
        await out.flush();
        done += 1;
        saved += 1;
        size += data.length;
        await _writeMark(mark, saved, segments.length, await out.position());
        progress?.call(done, total, size);
        submit();
      }
    } finally {
      finished = true;
      await out.close();
    }
  }

  try {
    // Both playlists first: their signed URLs expire long before a video finishes.
    final video = await segmentsOf(playlistUrl);
    final sound = audioUrl == null ? null : await segmentsOf(audioUrl);
    total = video.length + (sound?.length ?? 0);
    final ts = '$dest.part.ts', audio = sound == null ? null : '$dest.part.audio.ts';
    await save(video, ts);
    if (sound != null) await save(sound, audio!);
    muxing?.call();
    final saved = await remux(ts, dest, audio);
    for (final leftover in [ts, ?audio]) {
      for (final file in [leftover, '$leftover.done']) {
        if (file != saved && File(file).existsSync()) await File(file).delete();
      }
    }
    return saved;
  } finally {
    if (http == null) client.close();
  }
}

/// One CDN serves each segment's program table (PAT) with its 6-byte packet header cut off.
/// ffmpeg copes; Android then doesn't recognise the file at all. Put the header back.
Uint8List _repairPat(Uint8List data) {
  if (data.length <= 370 || data[0] != 0x47 || data[188] != 0xB0 || data[189] != 0x0D || data[370] != 0x47) {
    return data;
  }
  return Uint8List(data.length + 6)
    ..setRange(0, 188, data)
    ..setRange(188, 194, const [0x47, 0x40, 0x00, 0x10, 0x00, 0x00])
    ..setRange(194, data.length + 6, data, 188);
}

/// First index of [needle] in [data], looking at no more than [limit] start positions.
int _indexOf(Uint8List data, List<int> needle, {int? limit}) {
  final last = min(data.length - needle.length, (limit ?? data.length) - 1);
  outer:
  for (var i = 0; i <= last; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (data[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}

/// (segments, bytes) already saved by an earlier run of the same stream, else (0, 0).
Future<(int, int)> _resumePoint(String ts, String mark, int total) async {
  try {
    final parts = (await File(mark).readAsString()).trim().split(RegExp(r'\s+')).map(int.parse).toList();
    final (done, count, offset) = (parts[0], parts[1], parts[2]);
    if (count != total || done > total || !File(ts).existsSync() || File(ts).lengthSync() < offset) return (0, 0);
    return (done, offset);
  } catch (_) {
    return (0, 0);
  }
}

Future<void> _writeMark(String mark, int done, int total, int offset) async {
  final tmp = File('$mark.tmp');
  await tmp.writeAsString('$done $total $offset\n', flush: true);
  await tmp.rename(mark);
}
