/// One anime: its episodes, a resolution, and Download.
library;

import 'package:flutter/material.dart';
import 'package:open_filex/open_filex.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../site.dart';
import '../state.dart';
import '../storage.dart';
import 'classic.dart';
import 'downloads_page.dart';
import 'grid.dart';

class AnimePage extends StatefulWidget {
  const AnimePage({super.key, required this.site, required this.search, required this.entry, required this.downloads});
  final Downloads downloads;
  final Anikoto site;
  final Search search;
  final Entry entry;

  @override
  State<AnimePage> createState() => _AnimePageState();
}

class _AnimePageState extends State<AnimePage> {
  Batch? _batch;
  int _height = 0; // 0 = best
  int _preferred = 0; // the last resolution picked, remembered across runs
  int _parallel = 1; // episodes downloading at once, remembered too

  Entry get entry => widget.entry;

  @override
  void initState() {
    super.initState();
    entry.addListener(_changed);
    SharedPreferences.getInstance().then((prefs) {
      _preferred = prefs.getInt('quality') ?? 0;
      _parallel = (prefs.getInt('parallel') ?? 1).clamp(1, maxParallel);
      _changed();
    });
    _changed();
  }

  @override
  void dispose() {
    entry.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (!mounted) return;
    final anime = entry.anime;
    if (anime != null && _batch == null) {
      final batch = _batch = widget.downloads.batch(widget.site, anime, entry.result.url)..entry = entry;
      if (!batch.started && !batch.original && anime.episodes.isNotEmpty && !anime.episodes.any((e) => e.dub)) {
        // Saying yes on opening ticks every episode, as dubbed shows start.
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (await _offerOriginal()) _batch!.checkAll(true);
        });
      }
    }
    final heights = _heights;
    _height = heights.contains(_preferred) ? _preferred : heights.first;
    if (!entry.loading) _batch?.estimate(_height);
    setState(() {});
  }

  /// Ask before downloading anything that isn't in English.
  Future<bool> _offerOriginal() async {
    if (!mounted) return false;
    final batch = _batch!;
    final none = !batch.anime.episodes.any((e) => e.dub);
    final answer = await showClassicDialog(
      context,
      title: 'No English audio',
      message:
          '${none ? 'This anime has' : 'This episode has'} no English audio.\n\n'
          'Download it in Japanese with English subtitles instead?',
      icon: Icons.help,
      buttons: const ['Yes', 'No'],
    );
    if (answer != 'Yes' || !mounted) return false;
    batch.allowOriginal();
    return true;
  }

  List<int> get _heights => entry.heights.isEmpty ? [0] : entry.heights;

  Future<void> _pick(int height) async {
    setState(() => _height = _preferred = height);
    _batch?.estimate(height);
    (await SharedPreferences.getInstance()).setInt('quality', height);
  }

  Future<void> _pickParallel(int count) async {
    setState(() => _parallel = count);
    (await SharedPreferences.getInstance()).setInt('parallel', count);
  }

  Future<void> _download() async {
    final batch = _batch!;
    if (batch.running) {
      batch.stop();
      return;
    }
    await Permission.notification.request(); // progress while the screen is off; optional
    if (!await hasAccess()) {
      if (!mounted) return;
      await showClassicDialog(
        context,
        title: 'Anikoto Downloader',
        message: 'Storage access was turned off. Turn it back on in settings to save episodes.',
        icon: Icons.warning,
        iconColor: const Color(0xFFC8A000),
      );
      await openAppSettings();
      return;
    }
    await batch.start(_height, parallel: _parallel);
  }

  Future<void> _row(int i) async {
    final batch = _batch!;
    final row = batch.rows[i];
    if (row.state == RowState.done && row.path != null) {
      final result = await OpenFilex.open(row.path!, type: row.path!.endsWith('.ts') ? 'video/mp2t' : 'video/mp4');
      if (result.type != ResultType.done && mounted) {
        await showClassicDialog(
          context,
          title: 'Anikoto Downloader',
          message: 'No app can play this video.\n\n${row.path}',
        );
      }
    } else if (batch.available(i)) {
      batch.toggle(i);
    } else if (!batch.running && await _offerOriginal()) {
      batch.toggle(i);
    }
  }

  Future<void> _details(int i) async {
    final batch = _batch!, row = batch.rows[i], ep = batch.anime.episodes[i];
    final text = [
      ep.title.isEmpty ? 'Episode ${ep.num}' : ep.title,
      if (!ep.dub) 'No English audio. Japanese with English subtitles is available.',
      if (row.error.isNotEmpty) row.error,
      if (row.path != null) row.path!,
    ].join('\n\n');
    await showClassicDialog(context, title: 'Episode ${ep.num}', message: text);
  }

  void _showDownloads() => Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => DownloadsPage(search: widget.search, downloads: widget.downloads),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final batch = _batch;
    return ListenableBuilder(
      listenable: batch ?? entry,
      builder: (context, _) => Scaffold(
        body: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TitleBar(
                title: entry.title,
                onBack: () => Navigator.of(context).maybePop(),
                action: DownloadsButton(downloads: widget.downloads, onTap: _showDownloads),
              ),
              _header(),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: ListPanel(child: batch == null ? _loading() : _episodes(batch)),
                ),
              ),
              _controls(batch),
              StatusBar(message: _message(batch), progress: batch?.overall),
            ],
          ),
        ),
      ),
    );
  }

  String _message(Batch? batch) {
    if (batch != null && (batch.running || batch.message != 'Ready')) return batch.message;
    if (entry.loading) return 'Loading…';
    if (entry.error.isNotEmpty) return entry.error;
    return batch?.message ?? 'Ready';
  }

  Widget _header() {
    final anime = entry.anime;
    final dub = anime?.episodes.where((e) => e.dub).length;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
      child: Row(
        children: [
          GestureDetector(
            onLongPress: entry.poster == null ? null : () => showPoster(context, entry.title, entry.poster!),
            child: Poster(bytes: entry.poster, width: 48),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  entry.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  anime == null
                      ? ''
                      : '${anime.episodes.length} episodes  ·  ${dub == 0 ? 'No English audio' : '$dub English dub'}',
                  style: const TextStyle(fontSize: 13),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _loading() => Center(
    child: entry.loading || entry.error.isEmpty
        ? const SizedBox(width: 160, child: ChunkedProgress(value: 0.35))
        : ClassicButton(label: 'Retry', onPressed: () => widget.search.load(entry)),
  );

  Widget _episodes(Batch batch) => ListView.builder(
    itemCount: batch.anime.episodes.length,
    itemExtent: 52,
    itemBuilder: (context, i) {
      final ep = batch.anime.episodes[i], row = batch.rows[i];
      final enabled = batch.available(i);
      final color = enabled ? Win.text : Win.disabled;
      return InkWell(
        onTap: () => _row(i),
        onLongPress: () => _details(i),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Row(
            children: [
              ClassicCheck(value: batch.checked.contains(i), enabled: enabled && !batch.running),
              SizedBox(
                width: 40,
                child: Text(
                  ep.num,
                  textAlign: TextAlign.right,
                  style: TextStyle(color: color, fontSize: 14),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  ep.title.isEmpty ? 'Episode ${ep.num}' : ep.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color, fontSize: 14),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(width: 92, child: _status(row, enabled, ep.dub)),
            ],
          ),
        ),
      );
    },
  );

  Widget _status(EpisodeRow row, bool enabled, bool dub) {
    if (row.state == RowState.muxing) {
      return Row(
        children: [
          const Expanded(child: BusyBar(height: 16)),
          const SizedBox(width: 4),
          Text(row.label, style: const TextStyle(fontSize: 11)),
        ],
      );
    }
    if (row.state == RowState.downloading) {
      return Row(
        children: [
          Expanded(child: ChunkedProgress(value: row.progress, height: 16)),
          SizedBox(
            width: 38,
            child: Text(row.label, textAlign: TextAlign.right, style: const TextStyle(fontSize: 12)),
          ),
        ],
      );
    }
    final text = !enabled && row.state == RowState.idle
        ? 'No English\naudio'
        : !dub && row.state == RowState.idle
        ? 'Japanese'
        : row.state == RowState.done && row.bytes > 0
        ? 'Done\n${sizeName(row.bytes)}'
        : row.label;
    final color = switch (row.state) {
      RowState.failed => const Color(0xFFC00000),
      RowState.done => const Color(0xFF006000),
      _ => enabled ? Win.text : Win.disabled,
    };
    return Text(
      text,
      textAlign: TextAlign.right,
      style: TextStyle(fontSize: 13, color: color),
    );
  }

  /// What the checked episodes will take up.
  String _size(Batch batch) {
    final height = batch.running ? batch.height : _height;
    final each = batch.sizes[height];
    if (each == null) return batch.sizing(height) || entry.loading ? 'Checking size…' : 'Size unknown';
    final count = batch.checked.where(batch.available).length;
    return ['≈ ${sizeName(each)} per episode', if (count > 1) '≈ ${sizeName(each * count)} for $count'].join('  ·  ');
  }

  Widget _controls(Batch? batch) {
    final running = batch?.running ?? false;
    final available = batch == null ? 0 : List.generate(batch.rows.length, batch.available).where((a) => a).length;
    final hasAny = available > 0;
    final allChecked = hasAny && batch!.checked.length == available;
    final heights = _heights;
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
      child: Column(
        children: [
          if (batch != null && hasAny) ...[
            Align(
              alignment: Alignment.centerLeft,
              child: Text(_size(batch), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
            ),
            const SizedBox(height: 4),
          ],
          Row(
            children: [
              const Expanded(child: Text('Episodes at once', style: TextStyle(fontSize: 14))),
              ClassicCombo<int>(
                values: [for (var n = 1; n <= maxParallel; n++) n],
                labels: [for (var n = 1; n <= maxParallel; n++) '$n'],
                value: _parallel,
                onChanged: running || batch == null ? null : _pickParallel,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              ClassicCombo<int>(
                values: heights,
                labels: heights.map(qualityName).toList(),
                value: running && heights.contains(batch!.height) ? batch.height : _height,
                onChanged: running || batch == null ? null : _pick,
              ),
              const SizedBox(width: 6),
              ClassicButton(
                label: allChecked ? 'None' : 'All',
                minWidth: 64,
                onPressed: running || !hasAny ? null : () => batch!.checkAll(!allChecked),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: ClassicButton(
                  label: running ? 'Stop' : 'Download',
                  bold: true,
                  minWidth: 0,
                  onPressed: !hasAny || (batch!.stopping) ? null : _download,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
