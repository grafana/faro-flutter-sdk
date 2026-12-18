import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

ui.FrameTiming at(int id, int start, {int? built}) => ui.FrameTiming(
  frameNumber: id,
  vsyncStart: start,
  buildStart: start + 1,
  buildFinish: built ?? start + 10,
  rasterStart: start + 20,
  rasterFinish: start + 30,
  rasterFinishWallTime: start + 30,
);

void main() {
  for (final trial in [
    'ordinary',
    'prefix',
    'duplicate',
    'behind',
    'missing-active',
    'late',
    'mismatch',
    'limit',
    'fresh-only',
    'lifecycle',
    'invalid-phase',
    'in-flight',
  ]) {
    testWidgets('restart order $trial', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      final slot = PersistentSlot(tester.binding);
      final t = dev.Timeline.now - 50000;
      final p = VisitProbe(
        sessionId: 'test',
        platform: 'ios',
        nextId: () => 'window',
      );
      final g = trial == 'ordinary'
          ? GuardedVisit(p, slot)
          : GuardedVisit.afterGap(p, slot, at(1, t));
      slot.install(g);
      addTearDown(g.stop);
      expect(g.usable, isTrue);
      void accept(List<ui.FrameTiming> list) =>
          expect(g.onTimings(list), isEmpty);
      void draw(int id) {
        g.onDraw(id);
        g.onPost(id);
      }

      void closed() {
        expect(g.usable, isFalse);
        expect(p.confirmedAfter(0, dev.Timeline.now + 100), isNull);
        expect(g.onTimings([at(9, t + 4000)]), isEmpty);
      }

      switch (trial) {
        case 'ordinary':
          draw(3);
          accept([at(2, t + 100), at(3, t + 200)]);
          closed();
        case 'prefix':
          accept([at(2, t + 100)]);
          expect(p.confirmedAfter(0, dev.Timeline.now + 100), isNull);
          draw(5);
          accept([at(4, t + 300), at(5, t + 400)]);
          expect(g.usable, isTrue);
          expect(g.skipped, 2);
          expect(p.confirmedAfter(0, dev.Timeline.now + 100), 5);
        case 'duplicate':
          accept([at(2, t + 100), at(2, t + 110)]);
          closed();
        case 'behind':
          accept([at(4, t + 400)]);
          g.onDraw(3);
          closed();
        case 'missing-active':
          final now = dev.Timeline.now;
          while (dev.Timeline.now <= now + 100) {}
          accept([at(2, now)]);
          closed();
        case 'late':
          draw(3);
          accept([at(3, t + 400)]);
          accept([at(2, t + 300)]);
          closed();
        case 'mismatch':
          draw(2);
          accept([at(3, t + 200)]);
          closed();
        case 'limit':
          accept(List.generate(257, (i) => at(i + 2, t + (i + 1) * 100)));
          expect(g.skipped, 256);
          closed();
        case 'fresh-only':
          draw(2);
          accept([at(2, t + 200)]);
          expect(g.usable, isTrue);
          expect(p.confirmedAfter(0, dev.Timeline.now + 100), 2);
          expect(g.skipped, 0);
        case 'lifecycle':
          g.didChangeAppLifecycleState(AppLifecycleState.paused);
          draw(2);
          closed();
        case 'invalid-phase':
          accept([at(2, t + 200, built: t + 400)]);
          closed();
        case 'in-flight':
          g.onDraw(2);
          accept([at(2, t + 200)]);
          closed();
      }
    });
  }
}
