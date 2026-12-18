import 'dart:async';
import 'dart:convert';
import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/faro.dart';
import 'package:faro/src/device_info/dynamic_device_state_provider.dart';
import 'package:faro/src/navigation/frame_visits/frame_visits.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'restart_guards_test.dart' show at;
import 'route_recovery_test.dart' show Scenario;

class _DeviceState extends Mock implements DynamicDeviceStateProvider {}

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

// Keep the dispatch visible to the mixin while bypassing every listener.
class _DispatchBinding extends AutomatedTestWidgetsFlutterBinding {
  bool skipListeners = false;

  @override
  void handleDrawFrame() {
    if (!skipListeners) super.handleDrawFrame();
  }
}

class _Binding extends _DispatchBinding with FaroFrameBinding {}

class _Run {
  final nav = Scenario();
  List<Payload> get bodies => _recorder.frames;
  late final FrameVisits visits;
  int id = 0;

  Future<void> mount(WidgetTester tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(
          key: nav.key,
          observers: [FaroNavigationObserver()],
          onGenerateRoute: (_) => nav.page('Catalog'),
        ),
      ),
    );
    visits = FrameVisits.active!;
    expect(Faro().meta.view?.name, 'Catalog');
  }

  Future<void> open(WidgetTester tester) async {
    await mount(tester);
    await tester.pumpAndSettle();
    visits.useManualFrames();
    unawaited(nav.nav.push(nav.page('Details')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 80));
    frame();
    visits.cut();
    expect(visits.routes.waiting, isTrue);
    await tester.pumpAndSettle();
    frame();
    expect(visits.routes.waiting, isFalse);
    expect(bodies, isEmpty);
  }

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

RawDialogRoute<void> _dialog({String? name}) => RawDialogRoute<void>(
  settings: RouteSettings(name: name),
  barrierDismissible: false,
  pageBuilder: (_, _, _) => const SizedBox.expand(),
);

void main() {
  _Binding();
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
  _visitTest('hidden navigators cannot claim a visible route', (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final count = ValueNotifier<int>(0);
    final root = _Run();
    final keys = List.generate(2, (_) => GlobalKey<NavigatorState>());
    final observers = List.generate(2, (_) => FaroNavigationObserver());
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: ValueListenableBuilder<int>(
          valueListenable: count,
          child: Navigator(
            key: root.nav.key,
            observers: [FaroNavigationObserver()],
            onGenerateRoute: (_) => root.nav.page('Catalog'),
          ),
          builder: (_, n, child) => Stack(
            children: [
              child!,
              for (var i = 0; i < n; i++)
                Offstage(
                  child: Navigator(
                    key: keys[i],
                    observers: [observers[i]],
                    onGenerateRoute: (_) => root.nav.page('Hidden$i'),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    root.visits = FrameVisits.active!..useManualFrames();
    final stale = root.visits.guard!;
    final late = root.draw(micros: 23000);
    for (final n in [1, 2, 1]) {
      count.value = n;
      await tester.pumpAndSettle();
      expect(FrameVisits.active?.routes.name, isNot(startsWith('Hidden')));
      FrameVisits.restart();
      await tester.pump();
      expect(FrameVisits.active?.guard, isNull);
      expect(stale.onTimings([late]), isEmpty);
    }
    unawaited(root.nav.nav.push(root.nav.page('Details')));
    await tester.pumpAndSettle();
    expect(FrameVisits.active?.guard, isNull);
    count.value = 0;
    await tester.pumpAndSettle();
    expect(FrameVisits.active?.guard, isNull);
    root.nav.nav.pop();
    await tester.pumpAndSettle();
    expect(FrameVisits.active, same(root.visits));
    expect(root.visits.guard, isNotNull);
    root.frame();
    root.healthy('Catalog');
    count.dispose();
  });
  _visitTest('leave an existing frame-data callback alone', (tester) async {
    final dispatcher = tester.platformDispatcher;
    final before = dispatcher.onFrameDataChanged;
    void app() {}
    dispatcher.onFrameDataChanged = app;
    try {
      final s = _Run();
      await s.mount(tester);
      expect(s.visits.guard, isNull);
      expect(dispatcher.onFrameDataChanged, same(app));
      FrameVisits.detach();
      expect(dispatcher.onFrameDataChanged, same(app));
      expect(s.bodies, isEmpty);
    } finally {
      dispatcher.onFrameDataChanged = before;
    }
  });
  _visitTest('child observer alone cannot claim the whole surface', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(
          onGenerateRoute: (_) => PageRouteBuilder<void>(
            settings: const RouteSettings(name: 'Outer'),
            pageBuilder: (_, _, _) => Navigator(
              observers: [FaroNavigationObserver()],
              onGenerateRoute: (_) => Scenario().page('Nested'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    expect(_recorder.frames, isEmpty);
  });

  _visitTest('duplicate observers on one root cannot start capture', (
    tester,
  ) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Navigator(
          observers: [FaroNavigationObserver(), FaroNavigationObserver()],
          onGenerateRoute: (_) => Scenario().page('Duplicate'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    expect(_recorder.frames, isEmpty);
  });
  for (final trigger in ['old callback', 'timing', 'opt-out']) {
    _visitTest('a replacement listener survives $trigger', (tester) async {
      final dispatcher = tester.platformDispatcher;
      final before = dispatcher.onFrameDataChanged;
      final s = _Run();
      await s.mount(tester);
      final old = dispatcher.onFrameDataChanged!;
      final guard = s.visits.guard!;
      void app() {}
      dispatcher.onFrameDataChanged = app;
      try {
        switch (trigger) {
          case 'old callback':
            old();
          case 'timing':
            s.visits.accept([at(1, s.nav.tick())]);
          case 'opt-out':
            Faro().enableDataCollection = false;
        }
        expect(guard.active, isFalse);
        expect(s.visits.guard, isNull);
        old();
        FrameVisits.detach();
        expect(dispatcher.onFrameDataChanged, same(app));
        expect(s.bodies, isEmpty);
      } finally {
        dispatcher.onFrameDataChanged = before;
      }
    });
  }
  for (final trigger in ['next start', 'delayed timing']) {
    _visitTest('a silent draw invalidates coverage on $trigger', (
      tester,
    ) async {
      final s = _Run();
      await s.mount(tester);
      final dispatcher = tester.platformDispatcher;
      final old = dispatcher.onFrameDataChanged!;
      final guard = s.visits.guard!;
      final prior = at(dispatcher.frameData.frameNumber, s.nav.tick() - 100);
      final binding = tester.binding as _Binding;
      binding.skipListeners = true;
      try {
        binding.handleDrawFrame();
      } finally {
        binding.skipListeners = false;
      }
      expect(guard.active, isTrue);
      if (trigger == 'next start') {
        old();
      } else {
        dispatcher.onReportTimings!([prior]);
      }
      expect(guard.active, isFalse);
      expect(dispatcher.onFrameDataChanged, isNull);
      binding.scheduleFrame();
      await tester.pump();
      final fresh = dispatcher.onFrameDataChanged!;
      expect(fresh, isNot(same(old)));
      old();
      expect(dispatcher.onFrameDataChanged, same(fresh));
      expect(s.visits.guard!.active, isTrue);
      expect(s.bodies, isEmpty);
    });
  }
  _visitTest('an engine start without a post drops the old interval', (
    tester,
  ) async {
    final s = _Run();
    await s.mount(tester);
    final dispatcher = tester.platformDispatcher;
    final old = dispatcher.onFrameDataChanged!;
    final guard = s.visits.guard!;
    old();
    expect(guard.active, isTrue);
    old();
    expect(guard.active, isFalse);
    expect(dispatcher.onFrameDataChanged, isNull);
    tester.binding.scheduleFrame();
    await tester.pump();
    final fresh = dispatcher.onFrameDataChanged!;
    expect(fresh, isNot(same(old)));
    old();
    old();
    expect(dispatcher.onFrameDataChanged, same(fresh));
    expect(s.visits.guard!.active, isTrue);
    expect(s.bodies, isEmpty);
    FrameVisits.detach();
    fresh();
    expect(dispatcher.onFrameDataChanged, isNull);
  });
  _visitTest('opt-out cancels a pending frame-data restart', (tester) async {
    final s = _Run();
    await s.mount(tester);
    final old = tester.platformDispatcher.onFrameDataChanged!;
    old();
    old();
    Faro().enableDataCollection = false;
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(tester.platformDispatcher.onFrameDataChanged, isNull);
    expect(s.visits.guard, isNull);
    expect(s.bodies, isEmpty);
  });
  _visitTest(
    'automatic mobile source uses the contract spelling',
    (tester) async {
      final s = _Run();
      await s.mount(tester);
      expect(s.visits.guard, isNotNull);
      final probe = s.visits.guard!.probe;
      expect(
        probe.platform,
        defaultTargetPlatform == TargetPlatform.iOS ? 'ios' : 'android',
      );
      probe.post(dev.Timeline.now, 42);
      expect(probe.observing, isTrue);
      FrameVisits.detach();
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );
  _visitTest('registered callbacks reject an unavailable timing frame ID', (
    tester,
  ) async {
    final s = _Run();
    await s.mount(tester);
    expect(s.visits.guard, isNotNull);
    final start = s.nav.tick();
    final installed = s.visits.guard!;
    final end = s.nav.tick();
    final timing = ui.FrameTiming(
      vsyncStart: start,
      buildStart: start,
      buildFinish: start,
      rasterStart: start,
      rasterFinish: end,
      rasterFinishWallTime: end,
    );
    // Check the input, not the test binding's advancing frame counter.
    expect(timing.frameNumber, -1);
    tester.platformDispatcher.onReportTimings!([timing]);
    expect(installed.usable, isFalse);
    expect(installed.loss, 'ambiguous restart');
    expect(s.visits.guard, isNull);
    Faro().enableDataCollection = false;
    await tester.pump(const Duration(seconds: 61));
    expect(s.visits.guard, isNull);
    expect(s.bodies, isEmpty);
  });
  _visitTest('a tracked router updates views without claiming frames', (
    tester,
  ) async {
    final router = GoRouter(
      observers: [FaroNavigationObserver()],
      routes: [
        for (final path in ['/', '/details'])
          GoRoute(path: path, name: path, builder: (_, _) => const SizedBox()),
      ],
    );
    addTearDown(router.dispose);
    final tracker = FaroRouterTracker(
      routeChanges: router.routerDelegate,
      viewNameExtractor: () =>
          router.routerDelegate.currentConfiguration.isEmpty
          ? null
          : router.state.fullPath,
    );
    addTearDown(tracker.dispose);
    await tester.pumpWidget(
      WidgetsApp.router(color: const Color(0xff000000), routerConfig: router),
    );
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    router.go('/details');
    await tester.pumpAndSettle();
    expect(Faro().meta.view?.name, '/details');
    expect(FrameVisits.active, isNull);
  });

  _visitTest('removing the top page resumes on the revealed page', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final page = s.nav.page('Checkout');
    unawaited(s.nav.nav.push(page));
    await tester.pumpAndSettle();
    s.frame();
    s.nav.nav.removeRoute(page);
    await tester.pumpAndSettle();
    expect(FrameVisits.active, same(s.visits));
    expect(Faro().meta.view?.name, 'Details');
    expect(s.visits.routes.waiting, isTrue);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('removing a dialog waits for fresh frames on the page', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final dialog = _dialog(name: 'Confirm');
    unawaited(s.nav.nav.push(dialog));
    await tester.pumpAndSettle();
    expect(s.visits.guard, isNull);
    s.nav.nav.removeRoute(dialog);
    await tester.pumpAndSettle();
    expect(FrameVisits.active, same(s.visits));
    expect(Faro().meta.view?.name, 'Details');
    expect(s.visits.routes.waiting, isTrue);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('removing a background page keeps the current visit', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final page = s.nav.page('Checkout');
    unawaited(s.nav.nav.push(page));
    await tester.pumpAndSettle();
    unawaited(s.nav.nav.push(s.nav.page('Receipt')));
    await tester.pumpAndSettle();
    s.frame();
    final guard = s.visits.guard;
    s.nav.nav.removeRoute(page);
    await tester.pumpAndSettle();
    expect(s.visits.guard, same(guard));
    expect(s.visits.routes.waiting, isFalse);
    s.healthy('Receipt');
  });

  _visitTest('late slow timing retains sealed view after animated pop', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final late = s.draw(micros: 28000);
    s.visits.cut();
    s.nav.nav.pop();
    await tester.pump();
    expect(Faro().meta.view!.name, 'Catalog');
    s.visits.accept([late, s.draw()]);
    final old = s.bodies.single;
    expect(old.meta!.view!.name, 'Details');
    expect(old.events.first.name, 'app.jank');
    expect(old.events.first.attributes!['app.jank.frame_count'], '1');
    expect(old.events.last.attributes!['app.jank.frame_count'], '0');
    expect(old.events.first.timestamp, old.events.last.timestamp);
    s.bodies.clear();
    s.visits.cut();
    expect(s.visits.routes.waiting, isTrue);
    await tester.pumpAndSettle();
    s.frame();
    s.healthy('Catalog');
  });
  for (final timingFirst in [true, false]) {
    _visitTest('missing post; timing first: $timingFirst', (tester) async {
      final s = _Run();
      await s.open(tester);
      s.frame();
      final old = s.visits.guard!;
      final missed = s.draw(micros: 35000, post: false);
      if (!timingFirst) old.onDraw(++s.id);
      s.visits.cut();
      s.visits.accept([missed]);
      expect(old.loss, 'missing post');
      expect(s.visits.guard, isNot(same(old)));
      old.onPost(missed.frameNumber);
      expect(s.visits.routes.waiting, isTrue);
      s.frame();
      expect(s.visits.routes.waiting, isFalse);
      s.healthy('Details');
    });
  }
  _visitTest('missing timing never releases a false zero', (tester) async {
    final s = _Run();
    await s.open(tester);
    final lost = s.visits.guard!;
    s.frame();
    s.draw(micros: 27000);
    s.visits.cut();
    s.frame();
    expect(s.bodies, isEmpty);
    expect(lost.active, isFalse);
    expect(lost.probe.observing, isFalse);
    expect(s.visits.routes.waiting, isTrue);
    s.visits.cut();
    expect(s.bodies, isEmpty);
    s.frame();
    s.healthy('Details');
  });
  _visitTest('discard the entire detecting callback and every pending cut', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.frame();
    s.visits.cut();
    final wouldRelease = s.draw();
    final lost = s.draw(micros: 18000);
    s.draw();
    s.visits.cut();
    final old = s.visits.guard!;
    final batch = [wouldRelease, s.draw(), s.draw()];
    final queued = s.draw();
    s.visits.accept(batch);
    expect(old.active, isFalse);
    expect(s.bodies, isEmpty);
    expect(s.visits.routes.waiting, isTrue);
    old.onDraw(++s.id);
    old.onPost(s.id);
    expect(old.onTimings([lost]), isEmpty);
    s.visits.accept([queued]);
    expect(s.visits.guard!.skipped, 1);
    s.visits.cut();
    expect(s.visits.routes.waiting, isTrue);
    s.frame();
    s.healthy('Details');
  });
  _visitTest('repeated loss, including the first timing after restart', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    for (var i = 0; i < 4; i++) {
      final old = s.visits.guard!;
      s.draw();
      s.draw();
      s.visits.accept([s.draw(), s.draw()]);
      expect(old.active, isFalse);
      expect(s.visits.routes.waiting, isTrue);
      s.visits.cut();
      expect(s.bodies, isEmpty);
    }
    s.frame();
    s.healthy('Details');
  });
  for (final size in [256, 257]) {
    _visitTest('loss within a queue of $size frames', (tester) async {
      final s = _Run();
      await s.open(tester);
      final old = s.visits.guard!;
      final frames = List.generate(size, (_) => s.draw());
      s.visits.accept([frames.last]);
      expect(old.probe.observing, isFalse);
      expect(s.bodies, isEmpty);
      if (size > 256) {
        expect(s.visits.guard, isNull);
        expect(old.probe.missedTimings, isFalse);
      } else {
        expect(old.probe.missedTimings, isTrue);
        expect(s.visits.routes.waiting, isTrue);
        s.frame();
        s.healthy('Details');
      }
    });
  }
  _visitTest('ordered late timings do not trigger recovery', (tester) async {
    final s = _Run();
    await s.open(tester);
    final original = s.visits.guard!;
    final late = s.draw(micros: 26000);
    s.id += 7;
    final next = s.draw();
    s.visits.cut();
    final tail = s.draw();
    s.visits.accept([late]);
    expect(s.bodies, isEmpty);
    s.visits.accept([next, tail]);
    expect(s.visits.guard, same(original));
    final events = s.bodies.single.events;
    expect(events.first.attributes!['app.jank.frame_count'], '1');
    expect(events.last.attributes!['app.jank.frame_count'], '0');
    expect(events.first.attributes!['faro.jank.total_frames'], '2');
  });
  _visitTest('pre-restart raster tail cannot open a healthy window', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.draw(micros: 25000);
    final detecting = s.draw();
    // Both frames belong to the old observer. Only the second is still
    // rasterizing when the first callback detects loss.
    final old = s.draw();
    final pending = s.draw();
    final start = pending.timestampInMicroseconds(ui.FramePhase.vsyncStart);
    final oldGuard = s.visits.guard!;
    s.visits.accept([detecting]);
    final fresh = s.visits.guard!;
    expect(fresh, isNot(same(oldGuard)));
    expect(oldGuard.probe.missedTimings, isTrue);
    expect(dev.Timeline.now, lessThan(start + 400000));
    s.visits.accept([old]);
    s.visits.cut();
    expect(fresh.skipped, 1);
    expect(s.visits.routes.waiting, isTrue);
    expect(s.bodies, isEmpty);
    while (dev.Timeline.now <= start + 400000) {}
    s.visits.accept([
      ui.FrameTiming(
        frameNumber: pending.frameNumber,
        vsyncStart: start,
        buildStart: start + 2,
        buildFinish: start + 10,
        rasterStart: start + 20,
        rasterFinish: start + 400000,
        rasterFinishWallTime: start + 400000,
      ),
    ]);
    s.visits.cut();
    expect(fresh.skipped, 2);
    expect(s.visits.routes.waiting, isTrue);
    expect(s.bodies, isEmpty);
    s.frame();
    expect(s.visits.routes.waiting, isFalse);
    s.healthy('Details');
  });

  _visitTest('busy restart excludes only the pre-install prefix', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.draw();
    final detecting = s.draw();
    final stale = s.draw(micros: 29000);
    s.visits.accept([detecting]);
    final witness = s.draw();
    final queued = s.draw();
    s.visits.accept([stale, witness]);
    expect(s.visits.guard!.skipped, 1);
    expect(s.visits.routes.waiting, isFalse);
    s.visits.accept([queued]);
    s.healthy('Details');
  });
  _visitTest('loss on pop needs a new settled owner, then two distinct bands', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.draw();
    s.visits.cut();
    s.nav.nav.pop();
    await tester.pump();
    s.frame();
    final during = s.draw();
    await tester.pumpAndSettle();
    s.visits.accept([during]);
    s.visits.cut();
    expect(s.visits.routes.waiting, isTrue);
    s.frame();
    expect(s.visits.routes.waiting, isFalse);
    final slow = s.draw(micros: 17000);
    final frozen = s.draw(micros: 710000);
    s.visits.cut();
    unawaited(s.nav.nav.push(s.nav.page('Checkout')));
    await tester.pump();
    s.visits.accept([slow, frozen]);
    expect(s.bodies, isEmpty);
    s.frame();
    final body = s.bodies.single;
    expect(body.meta!.view!.name, 'Catalog');
    expect(body.meta!.session!.id, Faro().meta.session!.id);
    expect(body.events, hasLength(2));
    for (final event in body.events) {
      expect(event.name, 'app.jank');
      expect(event.attributes!['app.jank.frame_count'], '1');
      expect(event.attributes!['faro.jank.total_frames'], '2');
    }
    s.bodies.clear();
    await tester.pumpAndSettle();
    s.frame();
    s.healthy('Checkout');
  });
  for (final cause in ['pause', 'session', 'consent', 'dispose', 'metrics']) {
    _visitTest('restart cannot outlive $cause', (tester) async {
      final s = _Run();
      await s.open(tester);
      s.draw();
      s.frame();
      final guard = s.visits.guard!;
      final delayed = s.draw();
      switch (cause) {
        case 'pause':
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.paused,
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        case 'session':
          await Faro().resetSession();
        case 'consent':
          Faro().enableDataCollection = false;
          Faro().enableDataCollection = true;
        case 'dispose':
          FrameVisits.detach();
        case 'metrics':
          s.visits.didChangeMetrics();
      }
      s.visits.accept([delayed]);
      expect(guard.active, isFalse);
      expect(s.visits.guard, isNull);
      expect(s.bodies, isEmpty);
    });
  }
  for (final cause in [
    'duplicate',
    'unposted',
    'reversed',
    'stale',
    'bad phase',
  ]) {
    _visitTest('do not rearm on $cause timing after a hole', (tester) async {
      final s = _Run();
      await s.open(tester);
      final stale = s.draw();
      final later = s.draw();
      final tail = s.draw();
      switch (cause) {
        case 'duplicate':
          s.visits.accept([later, later]);
        case 'unposted':
          final time = s.nav.tick();
          while (dev.Timeline.now <= time + 100) {}
          s.visits.accept([later, at(tail.frameNumber + 1, time)]);
        case 'reversed':
          s.visits.accept([tail, later]);
        case 'stale':
          s.visits.accept([later]);
          s.visits.accept([stale]);
        case 'bad phase':
          final now = dev.Timeline.now;
          s.visits.accept([
            later,
            ui.FrameTiming(
              frameNumber: tail.frameNumber,
              vsyncStart: now - 100,
              buildStart: now - 10,
              buildFinish: now - 20,
              rasterStart: now - 5,
              rasterFinish: now,
              rasterFinishWallTime: now,
            ),
          ]);
      }
      expect(s.visits.guard, isNull);
      expect(s.bodies, isEmpty);
    });
  }
  for (final cause in ['session', 'consent', 'dispose', 'metrics', 'user']) {
    _visitTest('$cause invalidates a pending visit', (tester) async {
      final s = _Run();
      await s.open(tester);
      s.frame();
      s.visits.cut();
      final tail = s.draw();
      switch (cause) {
        case 'user':
          await Faro().setUser(const FaroUser(id: 'new-user'));
        case 'session':
          await Faro().resetSession();
        case 'consent':
          Faro().enableDataCollection = false;
          Faro().enableDataCollection = true;
        case 'dispose':
          FrameVisits.detach();
        case 'metrics':
          s.visits.didChangeMetrics();
      }
      s.visits.accept([tail]);
      expect(s.bodies, isEmpty);
      expect(s.visits.guard, isNull);
    });
  }

  _visitTest('same screen recovers after a session reset', (tester) async {
    final s = _Run();
    await s.open(tester);
    final oldId = Faro().meta.session!.id;
    await Faro().resetSession();
    expect(Faro().meta.session!.id, isNot(oldId));
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(s.visits.guard, isNotNull);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('missing device capture cannot borrow a later reading', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.frame();
    s.visits.cut();
    final provider = _DeviceState();
    when(() => provider.current).thenReturn(
      DynamicDeviceState(device: Device(batteryLevel: 10), network: Network()),
    );
    final transport = BatchTransport(
      payload: Payload(Meta()),
      batchConfig: BatchConfig(),
      transports: [_recorder],
      dynamicDeviceState: provider,
    );
    try {
      Faro().batchTransport = transport;
      transport.addEvent(Event('later'));
      s.frame();
      expect(s.bodies.single.meta!.device?.batteryLevel, isNull);
      transport.updatePayloadMeta(Meta());
      expect(_recorder.others.last.meta!.device?.batteryLevel, 10);
    } finally {
      transport.dispose();
    }
  });

  _visitTest(
    'iPadOS requires matching capture metadata and the iOS timing source',
    (tester) async {
      final s = _Run();
      final meta = Faro().meta;
      meta.os = Os(name: 'iPadOS');
      meta.session!.attributes!['device_os'] = 'iOS';
      await s.open(tester);
      s.frame(micros: 43000);
      meta.session!.attributes!['device_os'] = 'iPadOS';
      s.visits.cut();
      s.frame();
      expect(s.bodies, isEmpty);

      s.frame(micros: 43000);
      s.visits.cut();
      s.frame();
      if (defaultTargetPlatform == TargetPlatform.android) {
        expect(s.bodies, isEmpty);
        return;
      }
      final pair = s.bodies.single;
      expect(pair.meta!.os!.name, 'iPadOS');
      expect(pair.meta!.session!.attributes!['device_os'], 'iPadOS');
      expect(pair.events.map((e) => e.attributes!['app.jank.frame_count']), [
        '1',
        '0',
      ]);
      for (final event in pair.events) {
        expect(
          event.attributes!['faro.jank.timing_source'],
          'flutter.ios.frame_timing.total_span',
        );
      }
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.iOS,
      TargetPlatform.android,
    }),
  );

  for (final key in ['Device_OS', 'device_o\u017f']) {
    _visitTest('conflicting $key invalidates only its captured interval', (
      tester,
    ) async {
      final s = _Run();
      final attrs = Faro().meta.session!.attributes!;
      attrs[key] = 'Android';
      await s.open(tester);
      s.frame(micros: 43000);
      attrs.remove(key);
      s.visits.cut();
      s.frame();
      expect(s.bodies, isEmpty);
      s.visits.cut();
      s.frame();
      expect(s.bodies.single.meta!.view!.name, 'Details');
      for (final event in s.bodies.single.events) {
        expect(event.name, 'faro.jank.coverage');
        expect(event.attributes!['app.jank.frame_count'], '0');
        expect(event.attributes, isNot(contains('faro.jank.contract_version')));
      }
    });
  }

  _visitTest('short visit waits for proof and keeps captured metadata', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final session = Faro().meta.session!;
    final late = s.draw(micros: 43000);
    s.nav.nav.pop();
    await tester.pump();
    expect(s.bodies, isEmpty);
    Faro().meta.session!.attributes!['phase'] = 'after';
    Faro().pushEvent('ordinary');
    s.visits.accept([late]);
    expect(s.bodies, isEmpty);
    s.frame();
    final report = s.bodies.single;
    expect(report.meta!.app!.name, 'test');
    expect(report.meta!.sdk!.name, 'faro-mobile-flutter');
    expect(report.meta!.session!.id, session.id);
    expect(report.meta!.session!.attributes, isNot(contains('phase')));
    expect(report.meta!.view!.name, 'Details');
    expect(report.events.first.attributes!['app.jank.frame_count'], '1');
    final ordinary = _recorder.others.singleWhere(
      (body) => body.events.any((e) => e.name == 'ordinary'),
    );
    expect(ordinary.meta!.view!.name, 'Catalog');
    expect(ordinary.meta!.session!.attributes!['phase'], 'after');
  });

  _visitTest('a gap can veto a short visit even after navigation', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.frame();
    s.draw(micros: 43000);
    s.nav.nav.pop();
    await tester.pumpAndSettle();
    s.frame();
    expect(s.bodies, isEmpty);
    s.frame();
    s.healthy('Catalog');
  });

  _visitTest('only a fresh witness can recover after lifecycle change', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final old = s.visits.guard!;
    final delayed = s.draw(micros: 43000);
    s.visits.cut();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    expect(s.visits.guard, isNull);
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(s.visits.guard, isNotNull);
    expect(s.visits.guard, isNot(same(old)));
    expect(old.onTimings([delayed]), isEmpty);
    s.visits.cut();
    expect(s.bodies, isEmpty);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('opted-out Navigator is released on unmount', (tester) async {
    final s = _Run();
    await s.mount(tester);
    Faro().enableDataCollection = false;
    expect(s.visits.guard, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    expect(s.visits.routes.closed, isTrue);
    expect(FrameVisits.active, isNull);
    Faro().enableDataCollection = true;
    final next = _Run();
    await next.mount(tester);
    expect(next.visits, isNot(same(s.visits)));
    expect(next.visits.guard, isNotNull);
    expect(next.bodies, isEmpty);
  });

  for (final name in <String?>[null, 'Filters']) {
    _visitTest('popup $name resumes only after dismissal and fresh frames', (
      tester,
    ) async {
      final s = _Run();
      await s.open(tester);
      final old = s.visits.guard!;
      final delayed = s.draw();
      final popup = _dialog(name: name);
      unawaited(s.nav.nav.push(popup));
      await tester.pumpAndSettle();
      expect(old.active, isFalse);
      expect(s.visits.guard, isNull);
      expect(old.onTimings([delayed]), isEmpty);
      s.nav.nav.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(s.visits.guard, isNull);
      expect(s.bodies, isEmpty);
      await tester.pumpAndSettle();
      expect(s.visits.routes.covered, isFalse);
      expect(s.bodies, isEmpty);
      // The first complete frame after dismissal must be the witness,
      // not a throwaway frame used to reinstall the observer.
      expect(FrameVisits.active, same(s.visits));
      expect(s.visits.guard, isNotNull);
      expect(s.visits.routes.waiting, isTrue);
      s.visits.cut();
      expect(s.bodies, isEmpty);
      s.frame();
      s.healthy('Details');
    });
  }

  _visitTest(
    'popup dismissed before page entrance does not count the transition',
    (tester) async {
      final s = _Run();
      await s.mount(tester);
      await tester.pumpAndSettle();
      s.visits.useManualFrames();
      final page = PageRouteBuilder<void>(
        settings: const RouteSettings(name: 'Details'),
        transitionDuration: const Duration(seconds: 2),
        pageBuilder: (_, _, _) => const SizedBox.expand(),
      );
      unawaited(s.nav.nav.push(page));
      await tester.pump();
      unawaited(s.nav.nav.push(_dialog()));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      s.nav.nav.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(page.animation!.status, AnimationStatus.forward);
      expect(s.visits.routes.covered, isFalse);
      s.frame();
      s.frame(micros: 23000);
      s.visits.cut();
      s.frame();
      expect(s.visits.routes.waiting, isTrue);
      expect(s.bodies, isEmpty);
      await tester.pumpAndSettle();
      s.frame();
      s.healthy('Details');
    },
  );

  _visitTest('a gesture outlasting popup dismissal still blocks coverage', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    unawaited(s.nav.nav.push(_dialog()));
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    s.nav.nav.didStartUserGesture();
    await tester.pumpAndSettle();
    expect(s.nav.nav.userGestureInProgress, isTrue);
    expect(s.visits.routes.covered, isFalse);
    s.frame();
    s.frame(micros: 23000);
    s.visits.cut();
    s.frame();
    expect(s.visits.routes.waiting, isTrue);
    expect(s.bodies, isEmpty);
    s.nav.nav.didStopUserGesture();
    await tester.pumpAndSettle();
    s.frame();
    s.healthy('Details');
  });

  _visitTest('opt-out during dismissal blocks a retained popup completion', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    unawaited(s.nav.nav.push(_dialog()));
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await tester.pump();
    Faro().enableDataCollection = false;
    await tester.pumpAndSettle();
    await tester.pump();
    expect(s.visits.guard, isNull);
    expect(s.bodies, isEmpty);
    Faro().enableDataCollection = true;
    tester.binding.scheduleFrame();
    await tester.pump();
    expect(s.visits.guard, isNotNull);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('stacked popups do not guess which route owns a frame', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    for (final name in ['First', 'Second']) {
      unawaited(s.nav.nav.push(_dialog(name: name)));
      await tester.pumpAndSettle();
      expect(s.visits.guard, isNull);
    }
    for (var i = 0; i < 2; i++) {
      s.nav.nav.pop();
      await tester.pump();
      expect(s.visits.guard, isNull);
      await tester.pumpAndSettle();
      if (i == 0) expect(s.visits.guard, isNull);
    }
    await tester.pump();
    expect(FrameVisits.active, same(s.visits));
    expect(s.visits.guard, isNotNull);
    expect(s.bodies, isEmpty);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('earlier dismissal cannot restart under another popup', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final first = _dialog(name: 'First');
    unawaited(s.nav.nav.push(first));
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await tester.pump();
    unawaited(s.nav.nav.push(_dialog(name: 'Details')));
    await tester.pumpAndSettle();
    expect(first.navigator, isNull);
    FrameVisits.restart();
    await tester.pump();
    expect(s.visits.guard, isNull);
    s.nav.nav.pop();
    await tester.pumpAndSettle();
    await tester.pump();
    expect(s.visits.guard, isNotNull);
    s.frame();
    s.healthy('Details');
  });

  _visitTest('two successive popup visits accept only new slow frames', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    for (var i = 0; i < 2; i++) {
      final stale = s.visits.guard!;
      final late = s.draw(micros: 22000);
      unawaited(s.nav.nav.push(_dialog(name: 'Details')));
      await tester.pumpAndSettle();
      FrameVisits.restart();
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(s.visits.guard, isNull);
      s.nav.nav.pop();
      await tester.pumpAndSettle();
      tester.binding.scheduleFrame();
      await tester.pump();
      expect(stale.onTimings([late]), isEmpty);
      expect(s.visits.guard, isNot(same(stale)));
      s.frame();
    }
    s.frame(micros: 43000);
    s.visits.cut();
    s.frame();
    expect(s.bodies.single.meta!.view!.name, 'Details');
    expect(
      s.bodies.single.events.map((e) => e.attributes!['app.jank.frame_count']),
      ['1', '0'],
    );
  });

  _visitTest(
    'both exiting dialogs must finish even if the lower finishes first',
    (tester) async {
      final s = _Run();
      await s.open(tester);
      RawDialogRoute<void> popup(int ms) => RawDialogRoute<void>(
        settings: const RouteSettings(name: 'Details'),
        barrierDismissible: false,
        pageBuilder: (_, _, _) => const SizedBox.expand(),
        transitionDuration: Duration(milliseconds: ms),
      );
      final lower = popup(50);
      final upper = popup(500);
      unawaited(s.nav.nav.push(lower));
      await tester.pumpAndSettle();
      unawaited(s.nav.nav.push(upper));
      await tester.pumpAndSettle();
      s.nav.nav.pop();
      await tester.pump();
      s.nav.nav.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(lower.navigator, isNull);
      expect(upper.navigator, isNotNull);
      FrameVisits.restart();
      await tester.pump();
      expect(s.visits.guard, isNull);
      await tester.pumpAndSettle();
      await tester.pump();
      expect(s.visits.guard, isNotNull);
      expect(s.visits.routes.waiting, isTrue);
      s.frame();
      s.healthy('Details');
    },
  );

  for (final push in [false, true]) {
    _visitTest('page settles before the dialog exits: push=$push', (
      tester,
    ) async {
      final s = _Run();
      await s.open(tester);
      final dialog = RawDialogRoute<void>(
        transitionDuration: const Duration(milliseconds: 900),
        pageBuilder: (_, _, _) => const SizedBox.expand(),
      );
      final result = s.nav.nav.push(dialog);
      await tester.pumpAndSettle();
      s.nav.nav.pop();
      await result;
      if (push) {
        unawaited(s.nav.nav.push(s.nav.page('Checkout')));
      } else {
        s.nav.nav.pop();
      }
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      final name = push ? 'Checkout' : 'Catalog';
      // Inspect the actual top page without removing any routes.
      s.nav.nav.popUntil((route) {
        final page = route as PageRoute<void>;
        expect(page.settings.name, name);
        expect(page.animation!.status, AnimationStatus.completed);
        expect(page.secondaryAnimation!.status, AnimationStatus.dismissed);
        return true;
      });
      expect(dialog.animation!.status, AnimationStatus.reverse);
      expect(s.visits.guard, isNull);
      expect(s.bodies, isEmpty);
      await tester.pumpAndSettle();
      await dialog.completed;
      expect(s.visits.routes.waiting, isTrue);
      expect(s.bodies, isEmpty);
      s.frame();
      s.healthy(name);
    });

    _visitTest(
      'page change during popup dismissal: push=$push',
      (tester) async {
        final s = _Run();
        await s.open(tester);
        final old = s.visits.guard!;
        final late = s.draw();
        final result = s.nav.nav.push(_dialog());
        await tester.pumpAndSettle();
        s.nav.nav.pop();
        await result;
        if (push) {
          unawaited(s.nav.nav.push(s.nav.page('Checkout')));
        } else {
          s.nav.nav.pop();
        }
        await tester.pump();
        expect(s.visits.routes.covered, isTrue);
        expect(s.visits.guard, isNull);
        await tester.pumpAndSettle();
        await tester.pump();
        expect(FrameVisits.active, same(s.visits));
        expect(s.visits.routes.covered, isFalse);
        expect(s.visits.guard, isNotNull);
        expect(old.onTimings([late]), isEmpty);
        expect(s.visits.routes.waiting, isTrue);
        s.visits.cut();
        expect(s.bodies, isEmpty);
        s.frame();
        s.frame(micros: 23000);
        expect(s.bodies, isEmpty);
        unawaited(s.nav.nav.push(s.nav.page('Receipt')));
        await tester.pumpAndSettle();
        s.frame();
        // The Receipt witness closes the destination's one-frame visit.
        final report = s.bodies.single;
        expect(report.meta!.view!.name, push ? 'Checkout' : 'Catalog');
        expect(
          report.events.map((e) => e.attributes!['app.jank.frame_count']),
          ['1', '0'],
        );
        for (final event in report.events) {
          expect(event.attributes!['faro.jank.total_frames'], '1');
        }
        s.bodies.clear();
        s.healthy('Receipt');
      },
      variant: const TargetPlatformVariant({
        TargetPlatform.iOS,
        TargetPlatform.android,
      }),
    );
  }

  _visitTest('only the final page resumes after overlapping dialog exits', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final lower = _dialog();
    final upper = RawDialogRoute<void>(
      transitionDuration: const Duration(seconds: 1),
      pageBuilder: (_, _, _) => const SizedBox.expand(),
    );
    final lowerResult = s.nav.nav.push(lower);
    await tester.pumpAndSettle();
    unawaited(s.nav.nav.push(upper));
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await tester.pump();
    s.nav.nav.pop();
    await lowerResult;
    unawaited(s.nav.nav.push(s.nav.page('Checkout')));
    await tester.pump();
    unawaited(s.nav.nav.push(s.nav.page('Receipt')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(lower.navigator, isNull);
    expect(upper.navigator, isNotNull);
    expect(s.visits.routes.covered, isTrue);
    expect(s.visits.guard, isNull);
    await tester.pumpAndSettle();
    await tester.pump();
    expect(s.visits.routes.waiting, isTrue);
    expect(s.bodies, isEmpty);
    s.frame();
    s.healthy('Receipt');
  });

  _visitTest('a replacement followed by a new popup waits for both exits', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final first = _dialog();
    final result = s.nav.nav.push(first);
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await result;
    unawaited(s.nav.nav.pushReplacement(s.nav.page('Checkout')));
    unawaited(s.nav.nav.push(_dialog(name: 'Confirm')));
    await tester.pumpAndSettle();
    expect(first.navigator, isNull);
    expect(s.visits.routes.covered, isTrue);
    expect(s.visits.guard, isNull);
    s.nav.nav.pop();
    await tester.pumpAndSettle();
    await tester.pump();
    expect(s.visits.routes.waiting, isTrue);
    s.frame();
    s.healthy('Checkout');
  });

  _visitTest('a same-name but different previous page cannot claim an exit', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final result = s.nav.nav.push(_dialog());
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await result;
    final stale = s.nav.page('Details');
    final next = s.nav.page('Receipt');
    final routes = s.visits.routes;
    // A matching pair of notifications must also match the stored page.
    routes.didPush(next, stale);
    routes.didChangeTop(next, stale);
    expect(routes.closed, isTrue);
    await tester.pumpAndSettle();
    expect(s.visits.guard, isNull);
    expect(s.bodies, isEmpty);
  });

  _visitTest('dialog completion cannot restart under an unsupported page', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    final result = s.nav.nav.push(_dialog());
    await tester.pumpAndSettle();
    s.nav.nav.pop();
    await result;
    unawaited(s.nav.nav.push(s.nav.page('Overlay', opaque: false)));
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    expect(s.visits.guard, isNull);
    expect(s.bodies, isEmpty);
  });

  _visitTest('unsupported overlay closes capture and releases the timer', (
    tester,
  ) async {
    final s = _Run();
    await s.open(tester);
    s.frame();
    unawaited(s.nav.nav.push(s.nav.page('Overlay', opaque: false)));
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    s.nav.nav.pop();
    await tester.pumpAndSettle();
    expect(FrameVisits.active, isNull);
    expect(s.bodies, isEmpty);
  });
}
