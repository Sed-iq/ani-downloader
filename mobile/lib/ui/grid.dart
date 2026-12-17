/// Anime as a grid of covers: three across on a phone, as many as fit on anything wider.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../state.dart';
import 'classic.dart';

int gridColumns(double width) => width < 600 ? 3 : max(3, width ~/ 150);

class AnimeGrid extends StatelessWidget {
  const AnimeGrid({super.key, required this.itemCount, required this.itemBuilder});
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      const gap = 6.0;
      final columns = gridColumns(box.maxWidth);
      final width = (box.maxWidth - gap * (columns + 1)) / columns;
      return GridView.builder(
        padding: const EdgeInsets.all(gap),
        itemCount: itemCount,
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: columns,
          crossAxisSpacing: gap,
          mainAxisSpacing: gap,
          // the cover, then two lines of title and two of detail
          mainAxisExtent: width * 1.4 + MediaQuery.textScalerOf(context).scale(66),
        ),
        itemBuilder: itemBuilder,
      );
    },
  );
}

/// One anime: tap to open, long-press to see the cover properly.
class AnimeCard extends StatelessWidget {
  const AnimeCard({
    super.key,
    required this.title,
    required this.poster,
    required this.details,
    required this.onTap,
    this.progress,
  });
  final String title;
  final Uint8List? poster;
  final String details;
  final VoidCallback onTap;
  final double? progress; // a bar over the foot of the cover

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: onTap,
    onLongPress: poster == null ? null : () => showPoster(context, title, poster!),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: Stack(
            fit: StackFit.expand,
            children: [
              Poster(bytes: poster),
              if (progress != null)
                Positioned(left: 4, right: 4, bottom: 4, child: ChunkedProgress(value: progress!, height: 14)),
            ],
          ),
        ),
        const SizedBox(height: 3),
        SizedBox(
          height: MediaQuery.textScalerOf(context).scale(60),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, height: 1.2),
              ),
              Text(
                details,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 11, height: 1.2, color: Win.shadow),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// A cover image in a sunken frame, blank until it loads.
class Poster extends StatelessWidget {
  const Poster({super.key, required this.bytes, this.width});
  final Uint8List? bytes;
  final double? width; // null fills the space given

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    height: width == null ? null : width! * 66 / 48,
    child: Bevel(
      edge: Edge.sunken,
      child: bytes == null
          ? const SizedBox.expand()
          : Image.memory(
              bytes!,
              width: double.infinity,
              height: double.infinity,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => const SizedBox.expand(),
            ),
    ),
  );
}

/// The cover, as large as the screen allows.
Future<void> showPoster(BuildContext context, String title, Uint8List bytes) => showDialog<void>(
  context: context,
  barrierColor: Colors.black54,
  builder: (context) => Dialog(
    backgroundColor: Colors.transparent,
    elevation: 0,
    insetPadding: const EdgeInsets.all(20),
    shape: const RoundedRectangleBorder(),
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 520),
      child: ClassicWindowFrame(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TitleBar(title: title),
            Flexible(
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: AspectRatio(
                  aspectRatio: 5 / 7,
                  child: Image.memory(bytes, fit: BoxFit.contain, filterQuality: FilterQuality.medium),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Center(
                child: ClassicButton(label: 'Close', onPressed: () => Navigator.of(context).pop()),
              ),
            ),
          ],
        ),
      ),
    ),
  ),
);

/// The title-bar button to the Downloads screen, counting the anime still going.
class DownloadsButton extends StatelessWidget {
  const DownloadsButton({super.key, required this.downloads, required this.onTap});
  final Downloads downloads;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: downloads,
    builder: (context, _) {
      final busy = downloads.running.length;
      return Semantics(
        button: true,
        label: 'Downloads',
        child: GestureDetector(
          onTap: onTap,
          child: SizedBox(
            height: 30,
            child: Bevel(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.download, size: 18, color: Win.text),
                  if (busy > 0) Text(' $busy', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
