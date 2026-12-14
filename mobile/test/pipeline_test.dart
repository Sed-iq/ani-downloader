// The batch scheduler: a limit on downloads, a slot freed early for muxing, and stopping.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kotodl/state.dart';

void main() {
  late List<int> started;
  late List<Completer<void>> fetched, muxed;
  var stop = false;

  setUp(() {
    started = [];
    fetched = List.generate(6, (_) => Completer<void>());
    muxed = List.generate(6, (_) => Completer<void>());
    stop = false;
  });

  Future<void> job(int i, void Function() release) async {
    started.add(i);
    await fetched[i].future;
    release();
    await muxed[i].future;
  }

  test('the next episode starts as soon as one begins muxing', () async {
    var ended = false;
    final run = pipeline(List.generate(6, (i) => i), 2, job).then((_) => ended = true);
    await pumpEventQueue();
    expect(started, [0, 1]);

    fetched[1].complete();
    await pumpEventQueue();
    expect(started, [0, 1, 2], reason: '1 is still muxing');

    muxed[1].complete();
    await pumpEventQueue();
    expect(started, [0, 1, 2], reason: 'a finished mux must not free the slot twice');

    for (final c in fetched) {
      if (!c.isCompleted) c.complete();
    }
    await pumpEventQueue();
    expect(started, [0, 1, 2, 3, 4, 5]);
    expect(ended, isFalse, reason: 'muxes are still running');

    for (final c in muxed) {
      if (!c.isCompleted) c.complete();
    }
    await run;
  });

  test('a failed job frees its slot', () async {
    final seen = <int>[];
    await expectLater(
      pipeline([0, 1, 2], 1, (i, _) async {
        seen.add(i);
        if (i == 0) throw StateError('boom');
      }),
      throwsStateError,
    );
    expect(seen, [0, 1, 2]);
  });

  test('stopping starts nothing new and waits for what is running', () async {
    final run = pipeline(List.generate(6, (i) => i), 3, job, stopped: () => stop);
    await pumpEventQueue();
    stop = true;
    for (var i = 0; i < 3; i++) {
      fetched[i].complete();
      muxed[i].complete();
    }
    await run;
    expect(started, [0, 1, 2]);
  });
}
