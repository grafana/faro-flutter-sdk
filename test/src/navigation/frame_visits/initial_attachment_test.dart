import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'restart_guards_test.dart' show at;

void main() {
  for (final platform in ['ios', 'android']) {
    testWidgets(
      '$platform in-flight frame with predicted vsync is never evidence',
      (tester) async {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpWidget(const SizedBox());
        final slot = PersistentSlot.manual(tester.binding);
        final p = VisitProbe(
          sessionId: 's',
          platform: platform,
          nextId: () => 'id',
        );
        // An iPhone timing had vsync 3760 us after post and raster finish
        // 3172 us after post. Model attachment on the post, not a fresh draw.
        final post = dev.Timeline.now;
        final g = GuardedVisit.atAttachment(p, slot, 12);
        slot.install(g);
        addTearDown(g.stop);
        while (dev.Timeline.now <= post + 4100) {}
        final prefix = ui.FrameTiming(
          frameNumber: 12,
          vsyncStart: post + 3760,
          buildStart: post - 120,
          buildFinish: post - 32,
          rasterStart: post + 10,
          rasterFinish: post + 3172,
          rasterFinishWallTime: post + 3172,
        );
        expect(g.onTimings([prefix]), isEmpty);
        expect(p.confirmedAfter(0, dev.Timeline.now + 1), isNull);
        if (platform == 'android') {
          expect(g.usable, isFalse);
          return;
        }
        expect(g.usable, isTrue);
        expect(g.skipped, 1);
        final fresh = at(14, dev.Timeline.now - 200);
        g.onDraw(14);
        g.onPost(14);
        expect(g.onTimings([fresh]), isEmpty);
        expect(p.confirmedAfter(post, dev.Timeline.now + 1), 14);
      },
    );
  }

  for (final scenario in [
    'prior only',
    'split',
    'mixed',
    'bare',
    'duplicate',
    'reversed',
    'after clock',
    'unknown id',
    'after id',
    'equal draw',
    'missing first',
    'active loss',
    'replayed prefix',
    'bound',
    'in flight',
    'in flight late build',
    'bad phases',
    'wrong clock for match',
    'stale after dispose',
  ]) {
    testWidgets('initial attachment $scenario', (tester) async {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpWidget(const SizedBox());
      final slot = PersistentSlot.manual(tester.binding);
      final p = VisitProbe(
        sessionId: 's',
        platform: 'android',
        nextId: () => 'window',
      );
      final earlier = dev.Timeline.now - 100000;
      final g = GuardedVisit.atAttachment(
        p,
        slot,
        scenario == 'unknown id' ? -1 : 300,
      );
      slot.install(g);
      addTearDown(g.stop);
      final now = dev.Timeline.now + 2;
      while (dev.Timeline.now <= now + 2000) {}
      void post(int id) {
        g.onDraw(id);
        g.onPost(id);
      }

      void batch(List<ui.FrameTiming> values) {
        expect(g.onTimings(values), isEmpty);
      }

      void accepted(int n) {
        expect(g.usable, isTrue, reason: g.loss);
        expect(g.skipped, n);
        expect(p.confirmedAfter(0, dev.Timeline.now + 1), 303);
      }

      void rejected() {
        expect(g.usable, isFalse);
        expect(p.observing, isFalse);
        expect(p.confirmedAfter(0, dev.Timeline.now + 1), isNull);
      }

      final old = at(300, earlier + 20000);
      final match = at(303, now);
      switch (scenario) {
        case 'prior only':
          batch([old]);
          expect(g.usable, isTrue);
          expect(p.confirmedAfter(0, dev.Timeline.now + 1), isNull);
          return;
        case 'split':
          batch([at(285, earlier)]);
          post(303);
          batch([old, match]);
          return accepted(2);
        case 'mixed':
          post(303);
          batch([old, match]);
          return accepted(1);
        case 'bare':
          post(303);
          batch([match]);
          return accepted(0);
        case 'duplicate':
          batch([old, old]);
        case 'reversed':
          batch([old, at(299, earlier)]);
        case 'after clock':
          batch([at(300, now)]);
        case 'unknown id':
          batch([old]);
        case 'after id':
          batch([at(301, earlier)]);
        case 'equal draw':
          post(300);
        case 'missing first':
          post(301);
          post(303);
          batch([old, match]);
          expect(p.missedTimings, isTrue);
        case 'active loss':
          post(303);
          batch([old, match]);
          post(304);
          post(305);
          batch([at(305, now + 500)]);
          expect(p.missedTimings, isTrue);
        case 'replayed prefix':
          post(303);
          batch([old, match]);
          batch([old]);
        case 'bound':
          batch(List.generate(257, (i) => at(i + 1, earlier + i * 100)));
          expect(g.skipped, 256);
        case 'in flight':
        case 'in flight late build':
          batch([
            ui.FrameTiming(
              frameNumber: 300,
              vsyncStart: earlier,
              buildStart: earlier + 1,
              buildFinish: scenario == 'in flight' ? earlier + 10 : now,
              rasterStart: scenario == 'in flight' ? earlier + 20 : now,
              rasterFinish: now,
              rasterFinishWallTime: now,
            ),
          ]);
          if (scenario == 'in flight') {
            expect(p.confirmedAfter(0, dev.Timeline.now + 1), isNull);
            post(303);
            batch([match]);
            return accepted(1);
          }
        case 'bad phases':
          batch([at(300, earlier, built: earlier + 100)]);
        case 'wrong clock for match':
          post(303);
          batch([at(303, earlier)]);
        case 'stale after dispose':
          g.stop();
          post(303);
          batch([old, match]);
      }
      rejected();
    });
  }
}
