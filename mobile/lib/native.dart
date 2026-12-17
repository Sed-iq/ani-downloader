/// The Android side (MainActivity.kt): storage root, remux, media scan, and the
/// foreground service that keeps a batch alive while the phone is locked.
library;

import 'dart:io';

import 'package:flutter/services.dart';

const _channel = MethodChannel('kotodl/native');

Future<int> sdkInt() async => await _channel.invokeMethod<int>('sdkInt') ?? 0;

/// The shared storage root, e.g. /storage/emulated/0.
Future<String> storageRoot() async => await _channel.invokeMethod<String>('storageRoot') ?? '/storage/emulated/0';

/// Remux [ts], plus the [audio] stream if the sound is separate, into the .mp4 [dest] with
/// MediaMuxer. If the phone can't, a stream with its own sound is kept next to it as .ts,
/// which video players still open. Separate sound fails instead: that .ts would be silent.
Future<String> remux(String ts, String dest, String? audio) async {
  var saved = dest;
  try {
    await _channel.invokeMethod<void>('remux', {'src': ts, 'dest': dest, 'audio': audio});
  } on PlatformException {
    if (audio != null) rethrow;
    saved = dest.replaceFirst(RegExp(r'\.mp4$'), '.ts');
    await File(ts).rename(saved);
  }
  await _channel.invokeMethod<void>('scan', {'path': saved}); // show it in the gallery
  return saved;
}

/// Leave for the home screen with the app, and any downloads, still running.
Future<void> moveToBackground() => _channel.invokeMethod('background');

/// Start the foreground service. Call while the app is on screen.
Future<void> serviceStart(String text) => _channel.invokeMethod('serviceStart', {'text': text});

/// Update the service's notification; [progress] is 0-1000, or null for none.
Future<void> serviceUpdate(String text, [int? progress]) =>
    _channel.invokeMethod('serviceUpdate', {'text': text, 'progress': progress});

/// Stop the service. [text], if given, stays behind as a plain notification.
Future<void> serviceStop([String? text]) => _channel.invokeMethod('serviceStop', {'text': text});
