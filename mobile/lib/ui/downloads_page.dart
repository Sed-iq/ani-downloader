/// Every anime being downloaded, or downloaded since the app opened.
library;

import 'package:flutter/material.dart';

import '../state.dart';
import 'anime_page.dart';
import 'classic.dart';
import 'grid.dart';

class DownloadsPage extends StatelessWidget {
  const DownloadsPage({super.key, required this.search, required this.downloads});
  final Search search;
  final Downloads downloads;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: ListenableBuilder(
        listenable: downloads,
        builder: (context, _) {
          final batches = downloads.started;
          final busy = downloads.running.length;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TitleBar(title: 'Downloads', onBack: () => Navigator.of(context).maybePop()),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
                  child: ListPanel(
                    child: batches.isEmpty
                        ? const Center(
                            child: Padding(
                              padding: EdgeInsets.all(20),
                              child: Text('Nothing downloading yet.', style: TextStyle(color: Win.shadow)),
                            ),
                          )
                        : AnimeGrid(itemCount: batches.length, itemBuilder: (context, i) => _card(context, batches[i])),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                child: ClassicButton(
                  label: 'Clear finished',
                  onPressed: batches.length > busy ? downloads.clearFinished : null,
                ),
              ),
              StatusBar(message: busy > 0 ? '$busy downloading' : 'Ready'),
            ],
          );
        },
      ),
    ),
  );

  Widget _card(BuildContext context, Batch batch) => AnimeCard(
    title: batch.anime.title,
    poster: batch.entry?.poster,
    details: batch.running ? '${batch.finished} of ${batch.total} done' : batch.message,
    progress: batch.overall,
    onTap: () => Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => AnimePage(site: batch.site, search: search, entry: batch.entry!, downloads: downloads),
      ),
    ),
  );
}
