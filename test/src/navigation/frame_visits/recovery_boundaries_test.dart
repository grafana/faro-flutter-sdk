import 'dart:async';
import 'dart:developer' as dev;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'restart_guards_test.dart' show at;
import 'route_recovery_test.dart' show Scenario;

void main() {
  testWidgets(
    'a cancelled back gesture needs a fresh match on the current route',
    (tester) async {
      final s = Scenario();
      await s.mount(tester);
      unawaited(s.nav.push(s.page('B')));
      await tester.pumpAndSettle();
      s.witness();
      s.cut();
      expect(s.opened, [1]);
      s.witness();
      s.nav.didStartUserGesture();
      s.witness();
      s.cut();
      expect(s.opened, [1]);
      expect(s.out, isEmpty);
      s.nav.didStopUserGesture();
      s.cut();
      expect(s.opened, [1]);
      s.witness();
      s.cut();
      expect(s.opened, [1, 1]);
      s.expected('B');
    },
  );

  testWidgets('a surface change prevents a delayed callback from restarting', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    final slot = PersistentSlot(tester.binding);
    final probe = Scenario().fresh();
    final g = GuardedVisit(probe, slot);
    slot.install(g);
    addTearDown(g.stop);
    g.onDraw(8);
    g.didChangeMetrics();
    g.onPost(8);
    expect(g.onTimings([at(8, dev.Timeline.now - 1000)]), isEmpty);
    expect(g.loss, 'metrics');
    expect(probe.observing, isFalse);
  });

  for (final problem in ['wrong id', 'empty', 'backwards', 'future']) {
    testWidgets('an unmatched timing stays terminal for $problem', (
      tester,
    ) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      final slot = PersistentSlot(tester.binding);
      final p = VisitProbe(
        sessionId: 'test',
        platform: 'android',
        nextId: () => 'id',
      );
      final g = GuardedVisit(p, slot);
      slot.install(g);
      addTearDown(g.stop);
      g.onDraw(4);
      final now = dev.Timeline.now;
      expect(
        g.onTimings([
          if (problem == 'wrong id') at(3, now - 2000),
          if (problem == 'backwards') at(4, now - 2000, built: now - 2000),
          if (problem == 'future') at(4, now + 10000000),
        ]),
        isEmpty,
      );
      expect(g.loss, 'unmatched draw');
      expect(g.usable, isFalse);
      g.onPost(4);
      expect(g.onTimings([at(4, now - 2000)]), isEmpty);
      expect(p.observing, isFalse);
    });
  }
  testWidgets('a lost pending timing invalidates the newly opened period', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.witness();
    s.post();
    s.cut();
    expect(s.opened, [1]);
    s.witness();
    s.cut();
    s.witness();
    expect(s.out, isEmpty);
    expect(s.probe.observing, isFalse);
  });
  testWidgets('first page with no recognised owner waits for a real change', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    s.recovery.interrupted();
    s.probe.dispose();
    s.probe = s.fresh();
    s.witness();
    s.cut();
    s.witness();
    s.cut();
    expect(s.opened, isEmpty);
    expect(s.out, isEmpty);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    expect(s.opened, [1]);
    s.expected('B');
  });
  test(
    'a queued slow frame crossing the fresh boundary invalidates the period',
    () {
      final p = VisitProbe(
        sessionId: 'test',
        platform: 'android',
        nextId: () => 'window',
      );
      var id = 0;
      Timing post(int start, int finish) {
        p.post(start + 5, ++id);
        return (
          id: id,
          startUs: start,
          buildUs: start,
          builtUs: start + 3,
          rasterUs: start + 4,
          endUs: finish,
          spanUs: finish - start,
        );
      }

      final before = post(100, 200);
      expect(p.timings(300, [before]), isEmpty);
      p.start(400, 'A');
      p.navigate(500, 'B');
      final stable = post(600, 700);
      expect(p.timings(800, [stable]), isEmpty);
      final crossing = post(900, 25000);
      expect(p.confirmedAfter(550, 1000), stable.id);
      p.withholdOpen();
      p.navigate(1000, 'B');
      final healthy = post(26000, 27000);
      expect(p.timings(28000, [crossing, healthy]), isEmpty);
      p.cut(29000, DateTime.utc(2026));
      final guard = post(30000, 31000);
      expect(p.timings(32000, [guard]), isEmpty);
      expect(p.observing, isTrue);
      p.cut(33000, DateTime.utc(2026));
      final tail = post(34000, 35000);
      expect(p.timings(36000, [tail]), hasLength(1));
    },
  );
}
