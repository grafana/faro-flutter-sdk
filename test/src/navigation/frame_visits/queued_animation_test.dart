import 'dart:async';
import 'dart:developer' as dev;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'restart_guards_test.dart' show at;
import 'route_recovery_test.dart' show Scenario;

void main() {
  testWidgets('a moving screen can resume with newer frames still queued', (
    tester,
  ) async {
    final s = Scenario();
    await s.mount(tester);
    unawaited(s.nav.push(s.page('B')));
    await tester.pumpAndSettle();
    s.witness();
    var pending = s.post();
    s.cut();
    expect(s.opened, [
      1,
    ], reason: 'waiting for every post strands the next screen');
    s.deliver(pending);
    s.witness();
    pending = s.post();
    s.cut();
    expect(s.out, isEmpty);
    s.deliver(pending);
    s.witness();
    expect(s.out.single['meta']['view']['name'], 'B');
    expect(
      s.out.single['events'][0]['attributes']['faro.jank.total_frames'],
      '2',
    );
  });
  testWidgets('a timing confirming an unpaired draw can start a new guard', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    final slot = PersistentSlot(tester.binding);
    final p = VisitProbe(
      sessionId: 'test',
      platform: 'ios',
      nextId: () => 'window',
    );
    final g = GuardedVisit(p, slot);
    slot.install(g);
    addTearDown(g.stop);
    g.onDraw(2);
    expect(g.onTimings([at(2, dev.Timeline.now - 2000)]), isEmpty);
    expect(
      g.loss,
      'missing post',
      reason: 'the final timing names the drawn frame whose post was skipped',
    );
    expect(g.usable, isFalse);
  });
}
