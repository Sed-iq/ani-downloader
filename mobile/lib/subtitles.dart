/// The site's subtitles are WebVTT; video players on phones are surest with SubRip.
library;

String vttToSrt(String vtt) {
  final time = RegExp(r'(?:(\d+):)?(\d\d):(\d\d)\.(\d{3})\s*-->\s*(?:(\d+):)?(\d\d):(\d\d)\.(\d{3})');
  String stamp(Match m, int i) => '${(m[i] ?? '0').padLeft(2, '0')}:${m[i + 1]}:${m[i + 2]},${m[i + 3]}';
  final out = StringBuffer();
  var n = 0;
  for (final block in vtt.replaceAll('\r', '').split(RegExp(r'\n[ \t]*\n'))) {
    final lines = block.split('\n');
    final at = lines.indexWhere(time.hasMatch);
    if (at < 0) continue; // the header, notes, styles
    final m = time.firstMatch(lines[at])!;
    final text = lines
        .sublist(at + 1)
        .map((l) => l.replaceAll(RegExp(r'<(?!/?[ibu]>)[^>]*>'), '')) // keep italic, bold, underline
        .join('\n')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .trim();
    if (text.isEmpty) continue;
    out.write('${++n}\n${stamp(m, 1)} --> ${stamp(m, 5)}\n$text\n\n');
  }
  return out.toString();
}
