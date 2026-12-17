/// Search a title (or paste a watch URL) and pick a result.
library;

import 'package:flutter/material.dart';

import '../native.dart';
import '../site.dart';
import '../state.dart';
import 'anime_page.dart';
import 'classic.dart';
import 'downloads_page.dart';
import 'grid.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.site});
  final Anikoto? site; // for tests

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final _site = widget.site ?? Anikoto();
  late final _search = Search(_site);
  final _downloads = Downloads();
  final _query = TextEditingController();

  @override
  void initState() {
    super.initState();
    _search.browse();
  }

  @override
  void dispose() {
    _search.dispose();
    _query.dispose();
    _site.http.close();
    super.dispose();
  }

  void _go() {
    FocusScope.of(context).unfocus();
    _search.search(_query.text);
  }

  void _open(Entry entry) {
    _search.load(entry); // retries a failed probe
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AnimePage(site: _site, search: _search, entry: entry, downloads: _downloads),
      ),
    );
  }

  void _showDownloads() => Navigator.of(context).push(
    MaterialPageRoute(
      builder: (_) => DownloadsPage(search: _search, downloads: _downloads),
    ),
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _downloads,
    builder: (context, child) => PopScope(
      // Leaving the app must not end the downloads, so Back only puts it away.
      canPop: _downloads.running.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) moveToBackground();
      },
      child: child!,
    ),
    child: Scaffold(
      body: SafeArea(
        child: ListenableBuilder(
          listenable: _search,
          builder: (context, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TitleBar(
                title: 'Anikoto Downloader',
                action: DownloadsButton(downloads: _downloads, onTap: _showDownloads),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                child: Row(
                  children: [
                    Expanded(
                      child: ClassicField(
                        controller: _query,
                        hint: 'Anime name or URL',
                        enabled: !_search.busy,
                        onSubmitted: (_) => _go(),
                      ),
                    ),
                    const SizedBox(width: 6),
                    ClassicButton(label: 'Search', bold: true, minWidth: 80, onPressed: _search.busy ? null : _go),
                  ],
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: ListPanel(
                    child: _search.entries.isEmpty
                        ? const SizedBox.expand()
                        : AnimeGrid(
                            key: ObjectKey(_search.entries), // a new list starts at the top
                            itemCount: _search.entries.length,
                            itemBuilder: (context, i) => _card(_search.entries[i]),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: 4),
              StatusBar(message: _search.message),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _card(Entry entry) {
    _search.poster(entry);
    return ListenableBuilder(
      listenable: entry,
      builder: (context, _) {
        final r = entry.result;
        final res = entry.heights.isNotEmpty
            ? entry.heights.map(qualityName).join(' · ')
            : entry.loading || entry.queued
            ? '…'
            : '';
        final meta = [
          if (r.kind.isNotEmpty) r.kind,
          if (entry.dub.isNotEmpty && entry.dub != '0') 'Dub ${entry.dub}' else 'No English audio',
        ].join(' · ');
        return AnimeCard(
          title: entry.title,
          poster: entry.poster,
          details: res.isEmpty ? meta : '$meta\n$res',
          onTap: () => _open(entry),
        );
      },
    );
  }
}
