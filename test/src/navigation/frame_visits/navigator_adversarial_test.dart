import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/faro.dart';
import 'package:faro/src/navigation/frame_visits/frame_visits.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'route_recovery_test.dart' show Scenario;

class _Recorder extends FaroTransport {
  _Recorder()
    : super(
        collectorUrl: 'https://unused.invalid',
        apiKey: 'unused',
        sessionIdResolver: () => Faro().meta.session!.id!,
      );
  final frames = <Payload>[];
  final others = <Payload>[];

  @override
  Future<void> send(Map<String, dynamic> payloadJson) async {
    final payload = Payload.fromJson(jsonDecode(jsonEncode(payloadJson)));
    if (payload.events.any(
      (e) => e.name == 'app.jank' || e.name == 'faro.jank.coverage',
    )) {
      frames.add(payload);
    } else {
      others.add(payload);
    }
  }
}

late _Recorder _recorder;

class _Binding extends AutomatedTestWidgetsFlutterBinding
    with FaroFrameBinding {
  final listeners = <ui.TimingsCallback>{};
  @override
  void addTimingsCallback(ui.TimingsCallback callback) {
    listeners.add(callback);
    super.addTimingsCallback(callback);
  }

  @override
  void removeTimingsCallback(ui.TimingsCallback callback) {
    listeners.remove(callback);
    super.removeTimingsCallback(callback);
  }
}

class _Run {
  final nav = Scenario();
  List<Payload> get bodies => _recorder.frames;
  late final FrameVisits visits;
  int id = 0;

  ui.FrameTiming draw({int micros = 100, bool post = true}) {
    final start = nav.tick();
    visits.guard!.onDraw(++id);
    if (post) visits.guard!.onPost(id);
    while (dev.Timeline.now <= start + micros) {}
    return ui.FrameTiming(
      frameNumber: id,
      vsyncStart: start,
      buildStart: start + 2,
      buildFinish: start + 10,
      rasterStart: start + 20,
      rasterFinish: start + micros,
      rasterFinishWallTime: start + micros,
    );
  }

  void frame({int micros = 100}) {
    visits.accept([draw(micros: micros)]);
    nav.tick();
  }

  void healthy(String name) {
    frame();
    visits.cut();
    expect(bodies, isEmpty);
    frame();
    final body = bodies.single;
    expect(body.meta!.session!.id, Faro().meta.session!.id);
    expect(body.meta!.view!.name, name);
    expect(body.events, hasLength(2));
    for (final e in body.events) {
      expect(e.name, 'faro.jank.coverage');
      expect(e.attributes!['app.jank.frame_count'], '0');
      expect(e.attributes!['faro.jank.total_frames'], '1');
    }
  }
}

void _visitTest(
  String description,
  WidgetTesterCallback test, {
  TestVariant<Object?> variant = const DefaultTestVariant(),
}) {
  testWidgets(description, (tester) async {
    try {
      // TargetPlatformVariant changes Flutter's platform, not dart:io's host.
      final os = switch (defaultTargetPlatform) {
        TargetPlatform.android => 'Android',
        TargetPlatform.iOS => 'iOS',
        _ => null,
      };
      if (os != null) {
        Faro().meta.os = Os(name: os);
        Faro().meta.session!.attributes!['device_os'] = os;
      }
      await test(tester);
    } finally {
      FrameVisits.detach();
    }
  }, variant: variant);
}

void main() {
  final binding = _Binding();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'test',
      packageName: 'test',
      version: '1',
      buildNumber: '1',
      buildSignature: 'test',
    );
    _recorder = _Recorder();
    await Faro().init(
      optionsConfiguration: FaroConfig(
        appName: 'test',
        appEnv: 'host',
        appVersion: '1',
        apiKey: 'unused',
        collectorUrl: null,
        transports: [_recorder],
        enableFlutterFrameReporting: true,
        batchConfig: BatchConfig(enabled: false),
        enableUiActivityMonitoring: false,
        persistSession: false,
        dynamicDeviceState: const DynamicDeviceStateConfig(
          battery: false,
          thermal: false,
          network: false,
        ),
      ),
    );
    expect(Faro().transports, [_recorder]);
  });
  tearDown(() async {
    await Faro.resetForTesting();
    BatchTransportFactory().reset();
  });

  const mobile = TargetPlatformVariant({
    TargetPlatform.iOS,
    TargetPlatform.android,
  });
  Widget root(
    _Run s,
    List<FaroNavigationObserver> observers, {
    String name = 'Catalog',
  }) => Navigator(
    key: s.nav.key,
    observers: observers,
    onGenerateRoute: (_) => s.nav.page(name),
  );
  Future<void> rebuild(WidgetTester t, Widget child) async {
    await t.pumpWidget(
      Directionality(textDirection: TextDirection.ltr, child: child),
    );
  }

  Future<void> mount(WidgetTester t, Widget child) async {
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await rebuild(t, child);
  }

  for (final n in [2, 3]) {
    _visitTest('$n observers on one Navigator must not attach', (t) async {
      final s = _Run();
      final observers = List.generate(n, (_) => FaroNavigationObserver());
      await mount(t, root(s, observers));
      expect(observers.every((o) => identical(o.navigator, s.nav.nav)), isTrue);
      final v = FrameVisits.active;
      if (v?.guard != null) {
        // No manual reattachment: use the guard installed by didChangeTop.
        s.visits = v!;
        s.id = t.platformDispatcher.frameData.frameNumber + 100;
        expect(t.platformDispatcher.onFrameDataChanged, isNotNull);
        s.frame();
        s.healthy('Catalog');
        fail(
          'one of $n observers attached and emitted a healthy coverage pair',
        );
      }
      expect(s.bodies, isEmpty);
    }, variant: mobile);
  }

  _visitTest('macOS: three observers, restart and navigation have no owner', (
    t,
  ) async {
    final s = _Run();
    await mount(t, root(s, List.generate(3, (_) => FaroNavigationObserver())));
    unawaited(s.nav.nav.push(s.nav.page('Later')));
    FrameVisits.restart();
    await t.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    expect(s.bodies, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  _visitTest(
    'dual observers followed by a third on a separate hidden Navigator',
    (t) async {
      final a = _Run();
      final h = _Run();
      final show = ValueNotifier(false);
      addTearDown(show.dispose);
      await mount(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: show,
          child: root(a, [FaroNavigationObserver(), FaroNavigationObserver()]),
          builder: (_, value, child) => Stack(
            children: [
              child!,
              if (value)
                Offstage(
                  child: root(h, [FaroNavigationObserver()], name: 'Hidden'),
                ),
            ],
          ),
        ),
      );
      expect(FrameVisits.active, isNull);
      show.value = true;
      await t.pump();
      expect(h.nav.nav.mounted, isTrue);
      expect(FrameVisits.active, isNull);
      expect(t.platformDispatcher.onFrameDataChanged, isNull);
      unawaited(h.nav.nav.push(h.nav.page('Catalog')));
      FrameVisits.restart();
      await t.pumpAndSettle();
      expect(FrameVisits.active, isNull);
      expect(a.bodies, isEmpty);
    },
    variant: mobile,
  );

  for (final hiddenFirst in [true, false]) {
    _visitTest(
      'hiddenFirst=$hiddenFirst: surviving root resumes on a clean push',
      (t) async {
        final a = _Run();
        final h = _Run();
        final show = ValueNotifier(true);
        addTearDown(show.dispose);
        await mount(
          t,
          ValueListenableBuilder<bool>(
            valueListenable: show,
            child: root(a, [FaroNavigationObserver()]),
            builder: (_, value, child) => Stack(
              children: [
                if (!hiddenFirst) child!,
                if (value)
                  Offstage(
                    child: root(h, [FaroNavigationObserver()], name: 'Hidden'),
                  ),
                if (hiddenFirst) child!,
              ],
            ),
          ),
        );
        final live = a.nav.nav;
        expect(FrameVisits.active?.guard, isNull);
        expect(
          FrameVisits.active?.routes.observedNavigator,
          same(hiddenFirst ? h.nav.nav : live),
        );
        show.value = false;
        await t.pumpAndSettle();
        expect(a.nav.nav, same(live));
        expect(h.nav.key.currentState, isNull);
        expect(FrameVisits.active?.guard, isNull);
        unawaited(live.push(a.nav.page('Receipt')));
        await t.pump();
        expect(Faro().meta.view?.name, 'Receipt');
        expect(
          FrameVisits.active?.routes.observedNavigator,
          same(live),
          reason: 'surviving root never reclaimed',
        );
        expect(FrameVisits.active!.guard, isNotNull);
        a.visits = FrameVisits.active!..useManualFrames();
        await t.pumpAndSettle();
        a.frame();
        a.healthy('Receipt');
      },
      variant: mobile,
    );
  }

  for (final stayHidden in [true, false]) {
    _visitTest('stayHidden=$stayHidden: only visible survivor may report', (
      t,
    ) async {
      final hidden = _Run();
      final visible = _Run();
      final show = ValueNotifier(true);
      addTearDown(show.dispose);
      const foreground = ValueKey('plain foreground');
      await mount(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: show,
          child: root(hidden, [FaroNavigationObserver()], name: 'Hidden'),
          builder: (_, live, child) => Stack(
            children: [
              Offstage(offstage: live || stayHidden, child: child),
              if (live)
                root(visible, [FaroNavigationObserver()])
              else if (stayHidden)
                const Positioned.fill(
                  child: ColoredBox(key: foreground, color: Color(0xffff1100)),
                ),
            ],
          ),
        ),
      );
      expect(FrameVisits.active?.guard, isNull);
      show.value = false;
      await t.pumpAndSettle();
      expect(visible.nav.key.currentState, isNull);
      expect(FrameVisits.active?.guard, isNull);
      unawaited(
        hidden.nav.nav.push(
          PageRouteBuilder<void>(
            settings: const RouteSettings(name: 'Background'),
            transitionDuration: Duration.zero,
            pageBuilder: (_, _, _) =>
                const ColoredBox(color: Color(0xff00ffff)),
          ),
        ),
      );
      await t.pump();
      final v = FrameVisits.active;
      final attached = v?.guard != null;
      if (stayHidden) {
        expect(find.byKey(foreground).hitTestable(), findsOneWidget);
        expect(find.byKey(hidden.nav.key), findsNothing);
      } else {
        expect(find.byKey(foreground), findsNothing);
        expect(find.byKey(hidden.nav.key), findsOneWidget);
        expect(attached, isTrue);
      }
      expect(find.byKey(hidden.nav.key, skipOffstage: false), findsOneWidget);
      if (attached) {
        expect(t.platformDispatcher.onFrameDataChanged, isNotNull);
        hidden.visits = v!;
        hidden.id = t.platformDispatcher.frameData.frameNumber + 100;
        hidden.frame();
        expect(v.routes.waiting, isFalse);
        hidden.frame(micros: 43000);
        hidden.visits.cut();
        hidden.frame();
        final p = hidden.bodies.single;
        expect(p.meta!.view!.name, 'Background');
        expect(p.events.map((e) => e.attributes!['app.jank.frame_count']), [
          '1',
          '0',
        ]);
        if (stayHidden) {
          fail('offstage Background accepted a synthetic slow frame');
        }
        return;
      }
      expect(hidden.bodies, isEmpty);
    }, variant: mobile);
  }

  for (final count in [0, 2]) {
    _visitTest('changing to $count observers ends ownership', (t) async {
      final s = _Run();
      await mount(t, root(s, [FaroNavigationObserver()]));
      final old = FrameVisits.active!.guard!;
      await rebuild(
        t,
        root(s, List.generate(count, (_) => FaroNavigationObserver())),
      );
      expect(old.active, isFalse);
      expect(FrameVisits.active, isNull);
      expect(s.bodies, isEmpty);
    }, variant: mobile);
  }

  for (final cause in ['new observer', 'unmatched view']) {
    _visitTest('next push recovers after $cause', (t) async {
      final s = _Run();
      final first = FaroNavigationObserver();
      await mount(t, root(s, [first]));
      await t.pumpAndSettle();
      final nav = s.nav.nav;
      s.visits = FrameVisits.active!..useManualFrames();
      s.frame();
      s.healthy('Catalog');
      s.bodies.clear();

      if (cause == 'new observer') {
        final guard = s.visits.guard!;
        await rebuild(t, root(s, [FaroNavigationObserver()]));
        expect(first.navigator, isNull);
        expect(FrameVisits.routesFor(first), isNull);
        expect(s.visits.guard, same(guard));
        expect(s.nav.nav, same(nav));
      } else {
        Faro().setViewMeta(name: 'other');
        s.visits.cut();
        expect(s.visits.guard, isNull);
      }
      unawaited(nav.push(s.nav.page('Billing')));
      await t.pumpAndSettle();
      expect(FrameVisits.active?.guard, isNotNull);
      expect(s.visits.routes.waiting, isTrue);
      expect(s.bodies, isEmpty);
      // This slow frame proves the new page is settled. It is not a sample.
      s.frame(micros: 43000);
      expect(s.visits.routes.waiting, isFalse);
      expect(
        s.bodies.map((p) => p.meta!.view!.name),
        cause == 'new observer' ? ['Catalog'] : isEmpty,
      );
      s.bodies.clear();
      s.healthy('Billing');
    }, variant: mobile);
  }

  for (final gap in [true, false]) {
    _visitTest('root replacement gap=$gap: push and pop can recover', (
      t,
    ) async {
      final a = _Run();
      final b = _Run();
      await mount(t, root(a, [FaroNavigationObserver()]));
      final stale = FrameVisits.active!;
      expect(stale.guard, isNotNull);
      if (gap) await mount(t, const SizedBox.expand());
      await mount(t, root(b, [FaroNavigationObserver()], name: 'Account'));
      await t.pumpAndSettle();
      expect(a.nav.key.currentState, isNull);
      expect(stale.guard, isNull);
      unawaited(b.nav.nav.push(b.nav.page('Billing')));
      await t.pumpAndSettle();
      b.nav.nav.pop();
      await t.pumpAndSettle();
      expect(Faro().meta.view?.name, 'Account');
      expect(
        FrameVisits.active?.routes.observedNavigator,
        same(b.nav.nav),
        reason: 'new root lost after push/pop',
      );
      b.visits = FrameVisits.active!..useManualFrames();
      b.frame();
      b.healthy('Account');
    }, variant: mobile);
  }

  _visitTest(
    'same hidden key reinserted before queued restart, then root pop',
    (t) async {
      final a = _Run();
      final h = _Run();
      final shown = ValueNotifier(false);
      addTearDown(shown.dispose);
      final hiddenObserver = FaroNavigationObserver();
      final priorListeners = binding.listeners.toSet();
      await mount(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: shown,
          child: root(a, [FaroNavigationObserver()]),
          builder: (_, show, child) => Stack(
            children: [
              child!,
              if (show)
                Offstage(child: root(h, [hiddenObserver], name: 'Details')),
            ],
          ),
        ),
      );
      final savedStart = t.platformDispatcher.onFrameDataChanged!;
      final savedTiming = binding.listeners.difference(priorListeners).single;
      a.visits = FrameVisits.active!..useManualFrames();
      expect(binding.listeners.contains(savedTiming), isFalse);
      await t.pumpAndSettle();
      a.frame();
      final stale = a.visits.guard!;
      final late = a.draw(micros: 21000);
      a.visits.cut();
      shown.value = true;
      await t.pumpAndSettle();
      final prior = h.nav.nav;
      expect(a.visits.guard, isNull);
      shown.value = false;
      await t.pumpAndSettle();
      expect(prior.mounted, isFalse);
      unawaited(a.nav.nav.push(a.nav.page('Details')));
      // Remount with the *same* name, key and observer before the queued post.
      shown.value = true;
      await t.pumpAndSettle();
      expect(h.nav.nav, isNot(same(prior)));
      expect(Faro().meta.view?.name, 'Details');
      savedStart();
      savedTiming([late]);
      FrameVisits.restart();
      t.binding.scheduleFrame();
      await t.pump();
      expect(a.visits.guard, isNull);
      expect(stale.onTimings([late]), isEmpty);
      shown.value = false;
      await t.pumpAndSettle();
      expect(a.visits.guard, isNull);
      a.nav.nav.pop();
      await t.pumpAndSettle();
      expect(a.visits.guard, isNotNull);
      savedStart();
      savedTiming([late]);
      expect(stale.onTimings([late]), isEmpty);
      expect(a.bodies, isEmpty);
      a.frame();
      expect(a.visits.routes.waiting, isFalse);
      a.frame(micros: 43000);
      a.frame(micros: 710000);
      a.visits.cut();
      expect(a.bodies, isEmpty);
      a.frame();
      final p = a.bodies.single;
      expect(p.meta!.view!.name, 'Catalog');
      expect(p.events, hasLength(2));
      for (final e in p.events) {
        expect(e.name, 'app.jank');
        expect(e.attributes!['app.jank.frame_count'], '1');
        expect(e.attributes!['faro.jank.total_frames'], '2');
      }
      a.bodies.clear();
      unawaited(a.nav.nav.push(a.nav.page('Receipt')));
      await t.pumpAndSettle();
      a.frame();
      // The trailing frame proving the preceding cut is itself a measured
      // Catalog frame. Pushing Receipt seals it; verify its original owner.
      final tail = a.bodies.single;
      expect(tail.meta!.view!.name, 'Catalog');
      expect(tail.events.map((e) => e.attributes!['app.jank.frame_count']), [
        '0',
        '0',
      ]);
      expect(tail.events.map((e) => e.attributes!['faro.jank.total_frames']), [
        '1',
        '1',
      ]);
      a.bodies.clear();
      a.healthy('Receipt');
    },
    variant: mobile,
  );

  for (final kind in [
    'replace',
    'popup',
    'interrupted',
    'complete',
    'rebuilt',
  ]) {
    _visitTest('deferred root: $kind', (t) async {
      final first = _Run();
      final survivor = _Run();
      final removed = ValueNotifier(false);
      addTearDown(removed.dispose);
      await mount(
        t,
        ValueListenableBuilder<bool>(
          valueListenable: removed,
          child: root(survivor, [FaroNavigationObserver()]),
          builder: (_, gone, child) => Stack(
            children: [
              if (!gone)
                Offstage(
                  child: root(first, [
                    FaroNavigationObserver(),
                  ], name: 'Hidden'),
                ),
              if (gone && kind == 'rebuilt')
                root(survivor, [FaroNavigationObserver()])
              else
                child!,
            ],
          ),
        ),
      );
      final nav = survivor.nav.nav;
      removed.value = true;
      await t.pumpAndSettle();
      expect(survivor.nav.nav, same(nav));
      expect(first.nav.key.currentState, isNull);
      expect(FrameVisits.active?.guard, isNull);
      if (kind == 'replace' || kind == 'popup') {
        if (kind == 'replace') {
          unawaited(nav.pushReplacement(survivor.nav.page('New')));
        } else {
          unawaited(
            nav.push(
              RawDialogRoute<void>(
                settings: const RouteSettings(name: 'Dialog'),
                pageBuilder: (_, _, _) => const SizedBox.expand(),
              ),
            ),
          );
        }
        await t.pump();
        expect(FrameVisits.active?.guard, isNull);
        await t.pumpAndSettle();
        if (kind == 'popup') nav.pop();
        await t.pumpAndSettle();
        FrameVisits.restart();
        t.binding.scheduleFrame();
        await t.pump();
        expect(FrameVisits.active?.guard, isNull);
        expect(survivor.bodies, isEmpty);
        return;
      }
      final route = survivor.nav.page('Details');
      unawaited(nav.push(route));
      await t.pump();
      expect(FrameVisits.active?.guard, isNotNull);
      survivor.visits = FrameVisits.active!..useManualFrames();
      await t.pump(const Duration(milliseconds: 70));
      expect(route.animation?.status, AnimationStatus.forward);
      final late = survivor.draw(micros: 43000);
      survivor.visits.cut();
      expect(survivor.visits.routes.waiting, isTrue);
      if (kind == 'interrupted') {
        nav.pop();
        await t.pump();
        expect(route.animation?.status, AnimationStatus.reverse);
        survivor.visits.cut();
        expect(survivor.visits.routes.waiting, isTrue);
      }
      await t.pumpAndSettle();
      if (kind == 'interrupted') {
        expect(route.navigator, isNull);
      } else {
        expect(route.animation?.status, AnimationStatus.completed);
      }
      survivor.visits.accept([late]);
      expect(survivor.visits.routes.waiting, isTrue);
      expect(survivor.bodies, isEmpty);
      survivor.frame();
      expect(survivor.visits.routes.waiting, isFalse);
      survivor.healthy(kind == 'interrupted' ? 'Catalog' : 'Details');
    }, variant: mobile);
  }
  for (final index in <int?>[0, 1, null]) {
    _visitTest('IndexedStack: wrapped root, selected index $index', (t) async {
      final host = _Run();
      final page = root(host, [FaroNavigationObserver()]);
      await mount(
        t,
        IndexedStack(
          index: index,
          children: [
            Padding(padding: const EdgeInsets.all(1), child: page),
            const SizedBox.expand(),
          ],
        ),
      );
      await t.pumpAndSettle();
      expect(find.byKey(host.nav.key, skipOffstage: false), findsOneWidget);
      expect(
        find.byKey(host.nav.key),
        index == 0 ? findsOneWidget : findsNothing,
      );
      unawaited(host.nav.nav.push(host.nav.page('Receipt')));
      await t.pump();
      expect(Faro().meta.view?.name, 'Receipt');
      expect(FrameVisits.active?.guard, index == 0 ? isNotNull : isNull);
      expect(host.bodies, isEmpty);
    }, variant: mobile);
  }
  _visitTest('IndexedStack: do not resume when still hidden', (t) async {
    final h = _Run();
    final v = _Run();
    final live = ValueNotifier(true);
    addTearDown(live.dispose);
    const key = ValueKey('plain');
    await mount(
      t,
      ValueListenableBuilder<bool>(
        valueListenable: live,
        child: root(h, [FaroNavigationObserver()], name: 'Hidden'),
        builder: (_, present, hidden) => IndexedStack(
          index: 1,
          children: [
            hidden!,
            if (present)
              root(v, [FaroNavigationObserver()])
            else
              const ColoredBox(
                key: key,
                color: Color(0xff880088),
                child: SizedBox.expand(),
              ),
          ],
        ),
      ),
    );
    live.value = false;
    await t.pumpAndSettle();
    unawaited(h.nav.nav.push(h.nav.page('Background')));
    await t.pump();
    expect(find.byKey(key).hitTestable(), findsOneWidget);
    expect(find.byKey(h.nav.key), findsNothing);
    expect(find.byKey(h.nav.key, skipOffstage: false), findsOneWidget);
    expect(
      FrameVisits.active?.guard,
      isNull,
      reason: 'hidden IndexedStack attached',
    );
    expect(h.bodies, isEmpty);
  }, variant: mobile);
}
