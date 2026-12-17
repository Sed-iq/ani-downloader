/// What the screens show: search results being probed, and a download batch.
/// The same logic as the desktop Window in kotodl/ui.py.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'hls.dart' as hls;
import 'native.dart' as native;
import 'site.dart';
import 'storage.dart';
import 'subtitles.dart';

const probeAhead = 12, probeWorkers = 4; // top results whose resolutions are checked unasked
const maxParallel = 5; // episodes downloading at once

/// Run [job] for each of [items] in order, with at most [limit] of them holding a slot. A job
/// may give its slot up early by calling `release`, so the next starts while it finishes;
/// otherwise the slot is freed when it ends. Nothing new starts once [stopped] says so.
/// Returns when every started job has ended.
Future<void> pipeline<T>(
  Iterable<T> items,
  int limit,
  Future<void> Function(T item, void Function() release) job, {
  bool Function()? stopped,
}) async {
  var free = limit;
  Completer<void>? freed;
  final started = <Future<void>>[];
  for (final item in items) {
    while (free == 0) {
      await (freed = Completer<void>()).future;
    }
    if (stopped?.call() ?? false) break;
    free--;
    var held = true;
    void release() {
      if (!held) return;
      held = false;
      free++;
      if (freed?.isCompleted == false) freed!.complete();
    }

    final running = job(item, release).whenComplete(release);
    running.ignore(); // an error surfaces from the wait below
    started.add(running);
  }
  await Future.wait(started);
}

String qualityName(int height) => height > 0 ? '${height}p' : 'Best';

String sizeName(int bytes) =>
    bytes >= 1000000000 ? '${(bytes / 1e9).toStringAsFixed(1)} GB' : '${max(1, (bytes / 1e6).round())} MB';

/// A limit shared by every batch, so many anime at once don't mean dozens of downloads.
class Slots {
  Slots(this._free);
  int _free;
  final _queue = <Completer<bool>>[];

  /// Wait for a slot. False if [cancel] came first.
  Future<bool> acquire(hls.CancelToken cancel) {
    if (cancel.isSet) return Future.value(false);
    if (_free > 0) {
      _free--;
      return Future.value(true);
    }
    final turn = Completer<bool>();
    _queue.add(turn);
    cancel.whenSet.then((_) {
      if (_queue.remove(turn)) turn.complete(false);
    });
    return turn.future;
  }

  void release() => _queue.isEmpty ? _free++ : _queue.removeAt(0).complete(true);
}

/// Every anime's batch. They belong here rather than to a screen, so downloads carry on
/// while the user browses, and they share one foreground service.
class Downloads extends ChangeNotifier {
  final slots = Slots(maxParallel);
  final _batches = <String, Batch>{};
  bool _serving = false;

  /// The same anime keeps one batch, whichever mirror or episode link led to it.
  static String _key(String url) =>
      Uri.parse(url.contains('://') ? url : 'https://$url').path.replaceFirst(RegExp(r'/ep-[^/]*$'), '');

  /// The batch for the anime at [url], made on first use.
  Batch batch(Anikoto site, Anime anime, String url) {
    final key = _key(url);
    final old = _batches[key];
    if (old != null && (old.running || old.started)) return old..refresh();
    final batch = Batch(site, anime, hub: this);
    batch.addListener(() {
      if (batch.started) notifyListeners();
    });
    return _batches[key] = batch;
  }

  /// Batches that were started, newest first.
  List<Batch> get started => _batches.values.where((b) => b.started).toList().reversed.toList();
  List<Batch> get running => _batches.values.where((b) => b.running).toList();

  void clearFinished() {
    _batches.removeWhere((_, b) => b.started && !b.running);
    notifyListeners();
  }

  Future<void> _serve() async {
    if (_serving) return;
    _serving = true;
    try {
      await native.serviceStart('Starting…');
    } catch (_) {} // no service: batches still run while the app is open
  }

  void _report() {
    final busy = running;
    if (busy.isEmpty) return;
    final total = busy.fold(0.0, (sum, b) => sum + (b.overall ?? 0)) / busy.length;
    final text = busy.length == 1
        ? '${busy.first.anime.title}: ${busy.first.finished} of ${busy.first.total} done'
        : 'Downloading ${busy.length} anime';
    unawaited(native.serviceUpdate(text, (total * 1000).round()).catchError((_) {}));
  }

  Future<void> _ended(String summary) async {
    if (running.isNotEmpty) return _report();
    _serving = false;
    try {
      await native.serviceStop(summary);
    } catch (_) {}
  }
}

/// A search result and what has been learned about it so far.
class Entry extends ChangeNotifier {
  Entry(this.result);
  final Result result;
  Anime? anime;
  List<int> heights = []; // tallest first
  Uint8List? poster;
  String error = '';
  bool queued = false; // waiting in the background probe
  bool loading = false, done = false;
  bool _posterAsked = false;

  String get title => anime?.title ?? result.title;
  String get dub => result.dub.isNotEmpty ? result.dub : '${anime?.episodes.where((e) => e.dub).length ?? ''}';

  void changed() => notifyListeners();
}

class Search extends ChangeNotifier {
  Search(this.site);
  final Anikoto site;
  int _gen = 0; // bumped by every search, so late answers to an older one are dropped
  List<Entry> entries = [];
  bool busy = false;
  bool welcome = false; // showing the random picks rather than a search
  String message = 'Ready';

  /// Random anime to fill the first screen.
  Future<void> browse() async {
    if (busy) return;
    final gen = ++_gen;
    entries = [];
    busy = welcome = true;
    message = 'Finding something to watch…';
    notifyListeners();
    List<Result> results = [];
    String? error;
    try {
      results = await site.browse();
    } catch (e) {
      error = brief(e);
    }
    if (gen != _gen) return;
    busy = false;
    entries = [for (final r in results) Entry(r)];
    message = error ?? 'Welcome! Search, or pick one of these.';
    notifyListeners();
  }

  /// Fetch a result's cover, once.
  void poster(Entry entry) {
    final url = entry.result.poster;
    if (url == null || entry.poster != null || entry._posterAsked) return;
    entry._posterAsked = true;
    unawaited(_poster(entry, url));
  }

  Future<void> search(String text) async {
    text = text.trim();
    if (busy) return;
    if (text.isEmpty) return browse(); // an empty box goes back to the welcome picks
    welcome = false;
    final gen = ++_gen;
    entries = [];
    busy = true;
    message = 'Searching…';
    notifyListeners();
    List<Result>? results;
    String? error;
    if (text.contains('://') || text.contains('/watch/')) {
      results = [Result(title: text, url: text)]; // a pasted watch link opens directly
    } else {
      try {
        results = await site.search(text);
      } catch (e) {
        error = brief(e);
      }
    }
    if (gen != _gen) return;
    busy = false;
    entries = [for (final r in results ?? <Result>[]) Entry(r)];
    message = error ?? (entries.isEmpty ? 'No English dub found' : '${entries.length} found');
    notifyListeners();
    final ahead = entries.take(probeAhead).toList();
    for (final e in ahead) {
      e.queued = true;
    }
    var next = 0;
    for (var w = 0; w < probeWorkers; w++) {
      unawaited(() async {
        while (gen == _gen && next < ahead.length) {
          final entry = ahead[next++];
          entry.queued = false;
          await load(entry);
        }
      }());
    }
  }

  /// Fetch a result's episode list, then its resolutions (every dub server's, combined).
  /// Does nothing if that's done or underway.
  Future<void> load(Entry entry) async {
    if (entry.done || entry.loading) return;
    entry
      ..loading = true
      ..error = ''
      ..changed();
    try {
      poster(entry);
      final anime = entry.anime ??= await site.anime(entry.result.url);
      entry.changed();
      if (entry.poster == null && anime.poster != null) unawaited(_poster(entry, anime.poster!));
      final dubbed = anime.episodes.where((e) => e.dub).firstOrNull;
      final first = dubbed ?? anime.episodes.firstOrNull;
      if (first == null) {
        entry.done = true;
        return;
      }
      final heights = <int>{};
      try {
        await for (final source in site.dubStreams(anime, first, dub: dubbed != null)) {
          heights.addAll(source.variants.keys); // servers can offer different sets
          entry
            ..heights = (heights.toList()..sort((a, b) => b - a))
            ..changed();
        }
      } catch (e) {
        entry.error = brief(e); // keep "Best"; each episode is resolved again at download time
      }
      entry.done = heights.isNotEmpty; // a failed check retries when opened again
    } catch (e) {
      entry.error = brief(e);
    } finally {
      entry
        ..loading = false
        ..changed();
    }
  }

  Future<void> _poster(Entry entry, String url) async {
    try {
      entry
        ..poster = await site.image(url)
        ..changed();
    } catch (_) {}
  }
}

enum RowState { idle, queued, resolving, downloading, muxing, done, failed, stopped }

class EpisodeRow {
  RowState state = RowState.idle;
  double progress = 0;
  String? path; // saved file
  int bytes = 0; // its size
  String error = '';

  String get label => switch (state) {
    RowState.idle => '',
    RowState.queued => 'Queued',
    RowState.resolving => 'Resolving…',
    RowState.downloading => '${(progress * 100).floor()}%',
    RowState.muxing => 'Muxing…',
    RowState.done => 'Done',
    RowState.failed => 'Failed',
    RowState.stopped => 'Stopped',
  };
}

/// One anime's episode list and the batch downloading it.
class Batch extends ChangeNotifier {
  Batch(this.site, this.anime, {required this.hub}) : rows = [for (final _ in anime.episodes) EpisodeRow()] {
    checked = {
      for (final (i, e) in anime.episodes.indexed)
        if (e.dub) i,
    };
    unawaited(_findSaved());
  }

  final Anikoto site;
  final Anime anime;
  final Downloads hub;
  final List<EpisodeRow> rows;
  late Set<int> checked;
  Entry? entry; // what the anime's screen needs, to reopen it from Downloads
  bool started = false; // listed under Downloads
  int height = 0; // of the batch last started
  int finished = 0, total = 0; // episodes of that batch

  /// Estimated bytes per episode, by resolution.
  final sizes = <int, int>{};
  final _sizing = <int>{};
  bool sizing(int height) => _sizing.contains(height);

  Future<void> estimate(int height) async {
    if (sizes.containsKey(height) || _sizing.contains(height)) return;
    final episode = anime.episodes.where((e) => e.dub).firstOrNull ?? anime.episodes.firstOrNull;
    if (episode == null) return;
    _sizing.add(height);
    notifyListeners();
    try {
      sizes[height] = await site.episodeSize(anime, episode, height, dub: episode.dub);
    } catch (_) {} // no estimate; asked again next time
    _sizing.remove(height);
    notifyListeners();
  }

  /// Forget saved episodes whose file has since been deleted.
  void refresh() {
    for (final row in rows) {
      if (row.state == RowState.done && row.path != null && !File(row.path!).existsSync()) {
        row
          ..state = RowState.idle
          ..path = null
          ..bytes = 0;
      }
    }
  }

  /// Whether episodes without English audio may be downloaded, as Japanese with subtitles.
  bool original = false;
  bool available(int i) => original || anime.episodes[i].dub;

  void allowOriginal() {
    original = true;
    notifyListeners();
  }

  hls.CancelToken? _cancel;
  String message = 'Ready';
  double? overall; // 0-1 while running
  String? folder;

  bool get running => _cancel != null;
  bool get stopping => _cancel?.isSet ?? false;

  void toggle(int i) {
    if (running || !available(i)) return;
    checked.contains(i) ? checked.remove(i) : checked.add(i);
    notifyListeners();
  }

  void checkAll(bool on) {
    if (running) return;
    checked = on
        ? {
            for (var i = 0; i < anime.episodes.length; i++)
              if (available(i)) i,
          }
        : {};
    notifyListeners();
  }

  String _name(Episode ep) {
    final width = anime.episodes.map((e) => e.num.length).fold(1, (a, b) => a > b ? a : b); // zero-pad so files sort
    return [
      cleanName(anime.title),
      ep.num.padLeft(width, '0'),
      cleanName(ep.title),
    ].where((s) => s.isNotEmpty).join(' - ');
  }

  /// An episode saved by an earlier run, as .mp4 or as the .ts fallback.
  String? _existing(String dir, Episode ep) {
    for (final ext in ['mp4', 'ts']) {
      final path = '$dir/${_name(ep)}.$ext';
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  Future<void> _findSaved() async {
    try {
      final dir = '${(await rootFolder()).path}/${cleanName(anime.title)}';
      if (!Directory(dir).existsSync()) return;
      for (final (i, ep) in anime.episodes.indexed) {
        final path = _existing(dir, ep);
        if (path != null && rows[i].state == RowState.idle) {
          rows[i]
            ..state = RowState.done
            ..path = path
            ..bytes = File(path).lengthSync();
          checked.remove(i);
        }
      }
      notifyListeners();
    } catch (_) {}
  }

  void stop() {
    _cancel?.set();
    message = 'Stopping…';
    notifyListeners();
  }

  /// Save the checked episodes, [parallel] of them downloading at a time.
  Future<void> start(int height, {int parallel = 1}) async {
    if (running) return;
    final jobs = [
      for (var i = 0; i < anime.episodes.length; i++)
        if (available(i) && checked.contains(i)) i,
    ];
    if (jobs.isEmpty) {
      message = 'Nothing checked';
      notifyListeners();
      return;
    }
    final cancel = _cancel = hls.CancelToken();
    started = true;
    this.height = height;
    finished = 0;
    total = jobs.length;
    for (final i in jobs) {
      rows[i]
        ..state = RowState.queued
        ..progress = 0
        ..error = '';
    }
    overall = 0;
    message = 'Starting…';
    notifyListeners();
    final String dir;
    try {
      dir = folder = (await animeFolder(anime.title)).path;
    } catch (e) {
      for (final i in jobs) {
        rows[i].state = RowState.idle;
      }
      message = "Can't create the folder: ${brief(e)}";
      overall = _cancel = null;
      notifyListeners();
      return;
    }
    await hub._serve();

    var saved = 0, failed = 0;
    final speeds = <int, double>{}; // bytes a second, for each episode being fetched
    await pipeline(jobs, parallel.clamp(1, maxParallel), (i, release) async {
      final ep = anime.episodes[i], row = rows[i];
      final existing = _existing(dir, ep);
      if (existing != null) {
        saved++;
        finished++;
        row
          ..state = RowState.done
          ..path = existing
          ..bytes = File(existing).lengthSync();
        notifyListeners();
        return;
      }
      if (!await hub.slots.acquire(cancel)) {
        row.state = RowState.stopped;
        return;
      }
      var held = true;
      void free() {
        if (!held) return;
        held = false;
        hub.slots.release();
      }

      row.state = RowState.resolving;
      _report(jobs, speeds);
      try {
        final source = await site.dubStream(anime, ep, height, ep.dub);
        // Fetched first: an episode in Japanese is no use saved without its subtitles.
        final vtt = source.subtitles;
        final subtitles = vtt == null
            ? null
            : vttToSrt((await site.http.get(Uri.parse(vtt), headers: {'referer': source.referer})).body);
        final began = DateTime.now(); // speed excludes resolving
        var shown = -1;
        row.path = await hls.download(
          pickVariant(source.variants, height),
          source.referer,
          '$dir/${_name(ep)}.mp4',
          audioUrl: source.audio,
          remux: native.remux,
          cancel: cancel,
          muxing: () {
            row.state = RowState.muxing;
            speeds.remove(i);
            free();
            release(); // the next episode downloads while this one muxes
            _report(jobs, speeds);
          },
          progress: (done, total, bytes) {
            final percent = done * 100 ~/ total;
            if (percent == shown) return;
            shown = percent;
            row
              ..state = RowState.downloading
              ..progress = done / total;
            final seconds = DateTime.now().difference(began).inMilliseconds / 1000;
            speeds[i] = bytes / (seconds > 0.001 ? seconds : 0.001);
            _report(jobs, speeds);
          },
        );
        if (subtitles != null) await File('$dir/${_name(ep)}.srt').writeAsString(subtitles);
        row
          ..state = RowState.done
          ..bytes = File(row.path!).lengthSync();
        saved++;
      } catch (e) {
        if (e is hls.Cancelled || cancel.isSet) {
          row.state = RowState.stopped;
        } else {
          failed++;
          row
            ..state = RowState.failed
            ..error = brief(e);
        }
      }
      free();
      speeds.remove(i);
      _report(jobs, speeds);
    }, stopped: () => cancel.isSet);

    for (final row in rows) {
      if (row.state == RowState.queued) row.state = RowState.idle;
    }
    for (final (i, row) in rows.indexed) {
      if (row.state == RowState.done) checked.remove(i);
    }
    final parts = ['$saved saved', if (failed > 0) '$failed failed', if (cancel.isSet) 'stopped'];
    message = parts.join(',  ');
    overall = null;
    _cancel = null;
    notifyListeners();
    await hub._ended('${anime.title}: ${parts.join(', ')}');
  }

  /// The status bar, the Downloads card and the notification for a running batch.
  void _report(List<int> jobs, Map<int, double> speeds) {
    var ended = 0, muxing = 0, fetching = 0;
    var sum = 0.0;
    for (final i in jobs) {
      final row = rows[i];
      switch (row.state) {
        case RowState.done || RowState.failed:
          ended++;
          sum += 1;
        case RowState.muxing:
          muxing++;
          sum += 1;
        case RowState.resolving || RowState.downloading:
          fetching++;
          sum += row.progress;
        default:
          break;
      }
    }
    finished = ended;
    overall = sum / jobs.length;
    final speed = speeds.values.fold(0.0, (a, b) => a + b);
    if (!stopping) {
      message = [
        '$ended of ${jobs.length} done',
        if (fetching > 1) '$fetching downloading',
        if (muxing > 0) '$muxing muxing',
        if (speed > 0) '${(speed / 1e6).toStringAsFixed(1)} MB/s',
      ].join('  ·  ');
    }
    notifyListeners();
    hub._report();
  }
}
