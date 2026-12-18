import 'dart:async';
import 'dart:developer' as dev;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/route_recovery.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class Scenario {
  final key = GlobalKey<NavigatorState>();
  final opened = <int>[];
  final out = <Map<String, dynamic>>[];
  int seq = 0;
  int id = 0;
  late VisitProbe probe;
  late final recovery = RouteRecovery((name, at) => probe.navigate(at, name));
  final fixed = DateTime.utc(2026);
  NavigatorState get nav => key.currentState!;

  VisitProbe fresh() => VisitProbe(
    sessionId: 'test',
    platform: 'ios',
    nextId: () => 'id-${++seq}',
  );
  int tick() {
    final at = dev.Timeline.now;
    while (dev.Timeline.now <= at) {}
    return dev.Timeline.now;
  }

  Timing post() {
    final start = tick();
    probe.post(tick(), ++id);
    final end = tick();
    return (
      id: id,
      startUs: start,
      buildUs: start,
      builtUs: start,
      rasterUs: start,
      endUs: end,
      spanUs: end - start,
    );
  }

  void deliver(Timing f) {
    final result = probe.timings(tick(), [f]);
    out.addAll(result.map((s) => s.payload.toJson()));
  }

  void witness() => deliver(post());
  void cut() {
    final epoch = recovery.cut(probe, tick(), fixed);
    if (epoch != null) opened.add(epoch);
  }

  PageRoute<void> page(String name, {bool opaque = true}) =>
      PageRouteBuilder<void>(
        settings: RouteSettings(name: name),
        opaque: opaque,
        transitionDuration: const Duration(milliseconds: 220),
        reverseTransitionDuration: const Duration(milliseconds: 200),
        pageBuilder: (_, _, _) => const SizedBox.expand(),
        transitionsBuilder: (_, a, _, child) =>
            FadeTransition(opacity: a, child: child),
      );
  Future<void> mount(WidgetTester tester) async {
    probe = fresh();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(
          key: key,
          observers: [recovery],
          onGenerateRoute: (_) => page('A'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    witness();
    probe.start(tick(), 'A');
    addTearDown(() {
      recovery.dispose();
      probe.dispose();
    });
  }

  void expected(String name) {
    expect(out, isEmpty);
    witness();
    cut();
    expect(out, isEmpty);
    witness();
    expect(out.single['meta']['view']['name'], name);
    for (final e in out.single['events']) {
      expect(e['name'], 'faro.jank.coverage');
      expect(e['attributes']['faro.jank.total_frames'], '1');
    }
  }
}

void main() {
  testWidgets(
    'a pending frame alone cannot substitute for a post-settle match',
    (tester) async {
      final s = Scenario();
      await s.mount(tester);
      unawaited(s.nav.push(s.page('B')));
      await tester.pump();
      s.witness();
      s.cut();
      final early = s.post();
      await tester.pumpAndSettle();
      s.cut();
      s.deliver(early);
      s.cut();
      expect(s.opened, isEmpty);
      final deferred = s.post();
      s.cut();
      expect(s.opened, isEmpty);
      s.deliver(deferred);
      s.cut();
      expect(s.opened, [1]);
      s.expected('B');
    },
  );
  testWidgets(
    'a push cancelled mid-flight can only restart on the restored screen',
    (tester) async {
      final s = Scenario();
      await s.mount(tester);
      unawaited(s.nav.push(s.page('B')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      s.witness();
      s.cut();
      s.nav.pop();
      s.cut();
      await tester.pumpAndSettle();
      s.cut();
      expect(s.opened, isEmpty);
      s.witness();
      s.cut();
      expect(s.opened, [2]);
      s.expected('A');
    },
  );
  testWidgets(
    'a second push supersedes the first while it is still animating',
    (tester) async {
      final s = Scenario();
      await s.mount(tester);
      unawaited(s.nav.push(s.page('B')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 70));
      unawaited(s.nav.push(s.page('C')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 170));
      s.witness();
      s.cut();
      expect(s.opened, isEmpty);
      await tester.pumpAndSettle();
      s.witness();
      s.cut();
      expect(s.opened, [2]);
      s.expected('C');
    },
  );
  testWidgets('a replaced route with the same name needs fresh evidence', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    expect(s.opened, [1]);
    unawaited(s.nav.pushReplacement(s.page('B')));
    s.witness();
    await tester.pumpAndSettle();
    s.cut();
    expect(s.opened, [1]);
    s.witness();
    s.cut();
    expect(s.opened, [1, 2]);
    s.expected('B');
  });
  testWidgets('pending removal cannot restore a superseded owner', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    unawaited(s.nav.push(s.page('C')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    s.witness();
    s.cut();
    expect(s.opened, isEmpty);
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    expect(s.opened, [3]);
    s.expected('C');
  });
  testWidgets('disposal prevents old completions from opening a visit', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.nav.pop();
    s.recovery.dispose();
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    s.witness();
    s.cut();
    expect(s.opened, isEmpty);
    expect(s.out, isEmpty);
  });
  testWidgets('nonopaque overlay fails closed even after it leaves', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('Overlay', opaque: false)));
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    s.nav.pop();
    await tester.pumpAndSettle();
    s.witness();
    s.cut();
    s.witness();
    s.cut();
    expect(s.opened, isEmpty);
    expect(s.out, isEmpty);
  });
  testWidgets('an interrupted observer never reuses an old matched frame', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.witness();
    s.recovery.interrupted();
    s.probe.dispose();
    s.probe = s.fresh();
    s.cut();
    expect(s.opened, isEmpty);
    unawaited(s.nav.pushReplacement(s.page('C')));
    await tester.pumpAndSettle();
    s.cut();
    expect(s.opened, isEmpty);
    s.witness();
    s.cut();
    expect(s.opened, [2]);
    s.expected('C');
  });
}
