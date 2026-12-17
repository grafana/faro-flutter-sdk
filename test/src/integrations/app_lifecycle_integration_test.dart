import 'dart:async';

import 'package:faro/src/integrations/app_lifecycle_integration.dart';
import 'package:faro/src/models/event.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/session/session_manager.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:faro/src/user_actions/telemetry_router.dart';
import 'package:faro/src/user_actions/user_action_types.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockSessionManager extends Mock implements SessionManager {}

class _MockBatchTransport extends Mock implements BatchTransport {}

class _RecordingRouter implements TelemetryRouter {
  _RecordingRouter(this.log);

  final List<String> log;
  final List<Event> events = [];
  final List<SessionActivityKind> activities = [];
  final List<bool> skipBuffers = [];

  @override
  void ingest(
    TelemetryItem item, {
    required SessionActivityKind activity,
    bool skipBuffer = false,
  }) {
    final event = item.asEvent;
    if (event != null) {
      events.add(event);
      log.add('event ${event.attributes?.values.single}');
    }
    activities.add(activity);
    skipBuffers.add(skipBuffer);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(SessionActivityKind.passive);
  });

  late List<String> log;
  late _MockSessionManager sessionManager;
  late _RecordingRouter router;
  late StreamController<Object?> native;
  late AppLifecycleIntegration integration;

  setUp(() {
    log = [];
    sessionManager = _MockSessionManager();
    when(
      () => sessionManager.checkSession(activity: any(named: 'activity')),
    ).thenAnswer((invocation) {
      log.add('checkSession ${invocation.namedArguments[#activity]}');
    });
    router = _RecordingRouter(log);
    native = StreamController<Object?>();
    integration = AppLifecycleIntegration(
      telemetryRouter: router,
      sessionManager: sessionManager,
      openStream: () => native.stream,
    );
  });

  tearDown(() async {
    integration.dispose();
    unawaited(native.close());
  });

  Future<void> send(List<Object?> records) async {
    records.forEach(native.add);
    await Future<void>.delayed(Duration.zero);
  }

  Map<String, Object> record(
    String state,
    int millis, {
    bool isStartingState = false,
  }) => {
    'state': state,
    'timestampMillis': millis,
    'isStartingState': isStartingState,
  };

  group('AppLifecycleIntegration:', () {
    test('emits device.app.lifecycle with one attribute and the native '
        'timestamp', () async {
      integration.start(AppLifecyclePlatform.ios);
      await send([record('background', 1765790000000)]);

      final event = router.events.single;
      expect(event.name, 'device.app.lifecycle');
      expect(event.attributes, {'ios.app.state': 'background'});
      expect(
        event.timestamp,
        DateTime.fromMillisecondsSinceEpoch(
          1765790000000,
          isUtc: true,
        ).toIso8601String(),
      );
    });

    test('uses android.app.state on Android', () async {
      integration.start(AppLifecyclePlatform.android);
      await send([record('created', 1), record('foreground', 2)]);

      expect(router.events.map((e) => e.attributes), [
        {'android.app.state': 'created'},
        {'android.app.state': 'foreground'},
      ]);
    });

    test('drops a state that repeats the last one', () async {
      integration.start(AppLifecyclePlatform.ios);
      await send([
        record('inactive', 1),
        record('inactive', 2),
        record('active', 3),
        record('active', 4),
        record('inactive', 5),
      ]);

      expect(router.events.map((e) => e.attributes?['ios.app.state']), [
        'inactive',
        'active',
        'inactive',
      ]);
    });

    test('a foreground change is the session return and is checked before '
        'the event', () async {
      integration.start(AppLifecyclePlatform.ios);
      await send([
        record('inactive', 1),
        record('background', 2),
        record('foreground', 3),
        record('active', 4),
      ]);

      expect(log, [
        'event inactive',
        'event background',
        'checkSession SessionActivityKind.meaningful',
        'event foreground',
        'event active',
      ]);
      expect(router.activities.toSet(), {SessionActivityKind.passive});
      expect(router.skipBuffers.toSet(), {true});
    });

    test('a starting foreground is not a return', () async {
      integration.start(AppLifecyclePlatform.android);
      await send([
        record('foreground', 1, isStartingState: true),
        record('background', 2),
      ]);

      verifyNever(
        () => sessionManager.checkSession(activity: any(named: 'activity')),
      );
      await send([record('foreground', 3)]);
      verify(
        () => sessionManager.checkSession(
          activity: SessionActivityKind.meaningful,
        ),
      ).called(1);
    });

    test('a foreground after a recreated engine is still a return', () async {
      // The native side delivers each state once per process, so a new engine
      // starts with the next change, not with the starting state.
      integration.start(AppLifecyclePlatform.android);
      await send([record('foreground', 1)]);

      verify(
        () => sessionManager.checkSession(
          activity: SessionActivityKind.meaningful,
        ),
      ).called(1);
    });

    test('a background sends the open batch at once', () async {
      final transport = _MockBatchTransport();
      when(transport.sendNow).thenAnswer((_) async {});
      final flushing = AppLifecycleIntegration(
        telemetryRouter: router,
        sessionManager: sessionManager,
        transportResolver: () => transport,
        openStream: () => native.stream,
      )..start(AppLifecyclePlatform.android);
      addTearDown(flushing.dispose);

      await send([
        record('created', 1, isStartingState: true),
        record('foreground', 2),
      ]);
      verifyNever(transport.sendNow);

      await send([record('background', 3)]);
      verify(transport.sendNow).called(1);
      expect(log.last, 'event background');
    });

    group('on iOS, reports when the flush after a background is done', () {
      late _MockBatchTransport transport;
      late List<int> reports;

      AppLifecycleIntegration start({
        BatchTransport? Function()? transportResolver,
        Future<void> Function(int)? report,
        AppLifecyclePlatform platform = AppLifecyclePlatform.ios,
      }) {
        final started = AppLifecycleIntegration(
          telemetryRouter: router,
          sessionManager: sessionManager,
          transportResolver: transportResolver ?? () => transport,
          openStream: () => native.stream,
          reportBackgroundFlush:
              report ?? (timestampMillis) async => reports.add(timestampMillis),
        )..start(platform);
        addTearDown(started.dispose);
        return started;
      }

      setUp(() {
        transport = _MockBatchTransport();
        reports = [];
      });

      test('after every transport has the batch', () async {
        final flushed = Completer<void>();
        when(transport.sendNow).thenAnswer((_) => flushed.future);
        start();

        await send([
          record('active', 1, isStartingState: true),
          record('inactive', 2),
          record('background', 3),
        ]);
        expect(reports, isEmpty);

        flushed.complete();
        await Future<void>.delayed(Duration.zero);
        expect(reports, [3]);
      });

      test('when there is no transport', () async {
        start(transportResolver: () => null);
        await send([record('background', 4)]);
        expect(reports, [4]);
      });

      test('when the flush fails', () async {
        when(transport.sendNow).thenAnswer((_) async => throw StateError(''));
        start();
        await send([record('background', 5)]);
        expect(reports, [5]);
      });

      test('without throwing when the report fails', () async {
        when(transport.sendNow).thenAnswer((_) async {});
        start(
          report: (_) async => throw PlatformException(code: 'NATIVE_ERROR'),
        );
        await send([record('background', 6)]);
        verify(transport.sendNow).called(1);
      });

      test('not on Android', () async {
        when(transport.sendNow).thenAnswer((_) async {});
        start(platform: AppLifecyclePlatform.android);
        await send([record('background', 7)]);
        verify(transport.sendNow).called(1);
        expect(reports, isEmpty);
      });
    });

    test('ignores malformed records', () async {
      integration.start(AppLifecyclePlatform.ios);
      await send([
        null,
        'active',
        {'state': 'active'},
        {'state': 1, 'timestampMillis': 1},
      ]);

      expect(router.events, isEmpty);
    });

    test('sends nothing before start', () async {
      integration.onState('active', DateTime.utc(2026));
      expect(router.events, isEmpty);
    });

    test('reads the faro/app_lifecycle event channel by default', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = EventChannel(AppLifecycleIntegration.channelName);
      messenger.setMockStreamHandler(
        channel,
        MockStreamHandler.inline(
          onListen: (arguments, events) {
            events.success(record('created', 10));
            events.success(record('foreground', 20));
          },
        ),
      );
      addTearDown(() => messenger.setMockStreamHandler(channel, null));
      final defaultIntegration = AppLifecycleIntegration(
        telemetryRouter: router,
        sessionManager: sessionManager,
      )..start(AppLifecyclePlatform.android);
      addTearDown(defaultIntegration.dispose);
      await Future<void>.delayed(Duration.zero);

      expect(router.events.map((e) => e.attributes?['android.app.state']), [
        'created',
        'foreground',
      ]);
    });
  });
}
