import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

ui.FrameTiming timing(int id) {
  final now = dev.Timeline.now;
  return ui.FrameTiming(
    frameNumber: id,
    vsyncStart: now - 1000,
    buildStart: now - 900,
    buildFinish: now - 700,
    rasterStart: now - 600,
    rasterFinish: now - 10,
    rasterFinishWallTime: now - 10,
  );
}

void main() {
  testWidgets('a split old batch should not stop the next observed frame', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox());
    final slot = PersistentSlot(tester.binding);
    GuardedVisit fresh([ui.FrameTiming? last]) {
      final probe = VisitProbe(
        sessionId: 'demo',
        platform: 'android',
        nextId: () => 'id',
      );
      final guard = last == null
          ? GuardedVisit(probe, slot)
          : GuardedVisit.afterGap(probe, slot, last);
      slot.install(guard);
      addTearDown(guard.stop);
      return guard;
    }

    final before = fresh();
    expect(before.usable, isTrue, reason: before.loss);
    before.onDraw(21);
    // Missing post 21 detected at draw 22. Post 22 has no active owner.
    before.onDraw(22);
    before.onPost(22);
    expect(before.loss, 'missing post');
    final old = timing(21);
    final orphan = timing(22);
    expect(before.onTimings([old]), isEmpty);
    final next = fresh(old);
    expect(next.usable, isTrue);
    next.onDraw(23);
    next.onPost(23);
    expect(next.onTimings([orphan, timing(23)]), isEmpty);
    expect(next.skipped, 1);
    expect(
      next.usable,
      isTrue,
      reason: 'a timing from before reattachment must not poison frame 23',
    );
    expect(next.probe.confirmedAfter(0, dev.Timeline.now + 10), 23);
  });
}
