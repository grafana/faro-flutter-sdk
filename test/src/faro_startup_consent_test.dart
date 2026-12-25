import 'dart:async';
import 'dart:convert';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart' as otel;
import 'package:faro/src/configurations/batch_config.dart';
import 'package:faro/src/configurations/faro_config.dart';
import 'package:faro/src/configurations/sampling.dart';
import 'package:faro/src/core/pod.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/native_platform_interaction/faro_native_methods.dart';
import 'package:faro/src/session/session_sampling_provider.dart';
import 'package:faro/src/tracing/faro_exporter.dart';
import 'package:faro/src/tracing/faro_user_action_span_processor.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:faro/src/transport/faro_base_transport.dart';
import 'package:faro/src/transport/faro_transport.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockFaroNativeMethods extends Mock implements FaroNativeMethods {}

/// Lets a test decide when the first frame is rasterized. The default test
/// binding never reports one, so a cold start would never be read.
class _FirstFrameBinding extends AutomatedTestWidgetsFlutterBinding {
  Completer<void> firstFrame = Completer<void>();

  @override
  Future<void> get waitUntilFirstFrameRasterized => firstFrame.future;
}

/// Records payloads. [hold] keeps a send in flight until it completes.
class _HoldingTransport extends BaseTransport {
  final List<String> sent = [];
  Completer<void>? hold;

  @override
  Future<void> send(Map<String, dynamic> payloadJson) async {
    sent.add(jsonEncode(payloadJson));
    await hold?.future;
  }
}

/// Covers https://github.com/grafana/faro-flutter-sdk/issues/359 with the real
/// batch transport and collector transport. Only the HTTP client is fake.
void main() {
  final binding = _FirstFrameBinding();
  const consentKey = 'faro_enable_data_collection';

  group('Startup consent:', () {
    late List<Map<String, dynamic>> requests;
    late MockFaroNativeMethods nativeMethods;

    setUp(() async {
      binding.firstFrame = Completer<void>();
      await Faro.resetForTesting();
      BatchTransportFactory().reset();
      // The sampling decision is cached for the whole process.
      SessionSamplingProviderFactory().reset();
      SharedPreferences.setMockInitialValues({});
      PackageInfo.setMockInitialValues(
        appName: 'TestApp',
        packageName: 'com.grafana.example',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      requests = [];
      nativeMethods = MockFaroNativeMethods();
      when(() => nativeMethods.getAppStart()).thenAnswer((_) async => null);
      Faro().nativeChannel = nativeMethods;
    });

    tearDown(() async {
      BatchTransportFactory().instance?.dispose();
      await Faro.resetForTesting();
      BatchTransportFactory().reset();
    });

    FaroConfig createConfig({
      required bool batching,
      bool crashReporting = false,
      Sampling? sampling,
    }) => FaroConfig(
      enableCrashReporting: crashReporting,
      sampling: sampling,
      persistSession: !crashReporting,
      appName: 'TestApp',
      appVersion: '1.0.0',
      appEnv: 'test',
      apiKey: 'test-key',
      collectorUrl: 'https://collector.example/collect',
      batchConfig: BatchConfig(enabled: batching),
      persistUser: false,
      enableUiActivityMonitoring: false,
      transports: [
        FaroTransport(
          collectorUrl: 'https://collector.example/collect',
          apiKey: 'test-key',
          sessionIdResolver: () => Faro().meta.session!.id!,
          httpClient: MockClient((request) async {
            requests.add(jsonDecode(request.body) as Map<String, dynamic>);
            return http.Response('', 202);
          }),
        ),
      ],
    );

    Future<void> initFaro({bool batching = false}) async {
      await Faro().init(optionsConfiguration: createConfig(batching: batching));
      await pumpEventQueue();
    }

    /// Sends what is buffered. A new session closes the open payload.
    Future<void> flushBuffer() async {
      await Faro().resetSession();
      await pumpEventQueue();
    }

    List<dynamic> sent(String signal, String field) => [
      for (final request in requests)
        for (final item in request[signal] as List<dynamic>? ?? <dynamic>[])
          (item as Map<String, dynamic>)[field],
    ];

    List<dynamic> sentSessionIds() => [
      for (final request in requests)
        ((request['meta'] as Map<String, dynamic>)['session']
            as Map<String, dynamic>)['id'],
    ];

    Future<bool?> storedConsent() async {
      await pumpEventQueue();
      final preferences = await SharedPreferences.getInstance();
      return preferences.getBool(consentKey);
    }

    group('a choice made before init', () {
      test('is readable before init', () {
        Faro().enableDataCollection = false;

        expect(Faro().enableDataCollection, isFalse);
      });

      test('opt-out stays in effect after init and is persisted', () async {
        Faro().enableDataCollection = false;
        await initFaro();

        expect(Faro().enableDataCollection, isFalse);
        expect(await storedConsent(), isFalse);
      });

      test('opt-out wins over a persisted opt-in', () async {
        SharedPreferences.setMockInitialValues({consentKey: true});
        Faro().enableDataCollection = false;
        await initFaro();

        expect(Faro().enableDataCollection, isFalse);
        expect(await storedConsent(), isFalse);
      });

      test('opt-in wins over a persisted opt-out', () async {
        SharedPreferences.setMockInitialValues({consentKey: false});
        Faro().enableDataCollection = true;
        await initFaro();

        expect(Faro().enableDataCollection, isTrue);
        expect(await storedConsent(), isTrue);
        expect(sent('events', 'name'), ['session_start']);
      });

      test('the last value wins', () async {
        Faro().enableDataCollection = false;
        Faro().enableDataCollection = true;
        await initFaro();

        expect(Faro().enableDataCollection, isTrue);
        expect(sent('events', 'name'), ['session_start']);
      });

      test('opt-out sends nothing with immediate batching', () async {
        Faro().enableDataCollection = false;
        await initFaro();

        expect(requests, isEmpty);
      });

      test('opt-out buffers nothing with default batching', () async {
        Faro().enableDataCollection = false;
        await initFaro(batching: true);

        expect(BatchTransportFactory().instance?.isPayloadEmpty(), isTrue);
      });

      test('opt-out is in effect when appRunner starts', () async {
        bool? enabledInAppRunner;
        Faro().enableDataCollection = false;
        await Faro().runApp(
          optionsConfiguration: createConfig(batching: false),
          appRunner: () => enabledInAppRunner = Faro().enableDataCollection,
        );
        await pumpEventQueue();

        expect(enabledInAppRunner, isFalse);
        expect(requests, isEmpty);
      });
    });

    group('a persisted opt-out', () {
      setUp(() => SharedPreferences.setMockInitialValues({consentKey: false}));

      test('sends nothing on init', () async {
        await initFaro();

        expect(requests, isEmpty);
      });

      test('buffers nothing on init', () async {
        await initFaro(batching: true);

        expect(BatchTransportFactory().instance?.isPayloadEmpty(), isTrue);
      });
    });

    group('enabling collection while the app runs', () {
      setUp(() => SharedPreferences.setMockInitialValues({consentKey: false}));

      test('starts a new session with one session_start', () async {
        await initFaro();
        final sessionBeforeConsent = Faro().meta.session?.id;

        Faro().enableDataCollection = true;
        await pumpEventQueue();

        final session = Faro().meta.session?.id;
        expect(session, isNot(sessionBeforeConsent));
        expect(sent('events', 'name'), ['session_start']);
        expect(sentSessionIds(), [session]);
      });

      test('does not send telemetry from before consent', () async {
        await initFaro(batching: true);
        final sessionBeforeConsent = Faro().meta.session?.id;
        Faro().pushEvent('before_consent');

        Faro().enableDataCollection = true;
        Faro().pushEvent('after_consent');
        await flushBuffer();

        expect(sent('events', 'name'), contains('after_consent'));
        expect(sent('events', 'name'), isNot(contains('before_consent')));
        expect(sentSessionIds(), isNot(contains(sessionBeforeConsent)));
      });

      test('does not link the session from before consent', () async {
        await initFaro();
        // Links a session while collection is off. Enabling must clear it.
        await Faro().resetSession();
        expect(Faro().meta.session?.attributes, contains('previousSession'));

        Faro().enableDataCollection = true;
        await pumpEventQueue();

        expect(jsonEncode(requests), isNot(contains('previousSession')));
        final consented = Faro().meta.session?.id;
        await Faro().resetSession();
        expect(Faro().meta.session?.attributes?['previousSession'], consented);
      });

      test('drops a user action started before consent', () async {
        await initFaro(batching: true);
        Faro().startUserAction('before_consent');
        Faro().pushEvent('before_consent');

        Faro().enableDataCollection = true;
        expect(Faro().getActiveUserAction(), isNull);
        await flushBuffer();

        expect(sent('events', 'name'), everyElement('session_start'));
      });

      test('drops a span started before consent', () async {
        // The shared processor stays shut down after an earlier test's reset.
        pod.overrideProvider(
          faroSpanProcessorProvider,
          (_) => otel.SimpleSpanProcessor(FaroExporterFactory().create()),
        );
        addTearDown(() => pod.removeOverride(faroSpanProcessorProvider));
        await initFaro();
        final before = Faro().startSpanManual('before_consent');
        await Future<void>.delayed(const Duration(milliseconds: 20));

        Faro().enableDataCollection = true;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        before.end();
        Faro().startSpanManual('after_consent').end();
        await pumpEventQueue();

        final payloads = jsonEncode(requests);
        expect(payloads, contains('after_consent'));
        expect(payloads, isNot(contains('before_consent')));
      });

      test('keeps the session when collection was already on', () async {
        SharedPreferences.setMockInitialValues({consentKey: true});
        await initFaro();
        final session = Faro().meta.session?.id;

        Faro().enableDataCollection = true;
        await pumpEventQueue();

        expect(Faro().meta.session?.id, session);
        expect(sent('events', 'name'), ['session_start']);
      });
    });

    group('disabling collection while the app runs', () {
      test('discards buffered telemetry and the active action', () async {
        await initFaro(batching: true);
        Faro().pushEvent('buffered');
        Faro().startUserAction('active');
        Faro().pushEvent('in_action');

        Faro().enableDataCollection = false;
        expect(BatchTransportFactory().instance?.isPayloadEmpty(), isTrue);

        Faro().enableDataCollection = true;
        await flushBuffer();
        expect(sent('events', 'name'), everyElement('session_start'));
      });
    });

    group('cold start', () {
      setUp(() {
        when(() => nativeMethods.getAppStart()).thenAnswer(
          (_) async => <String, dynamic>{
            'appStartDurationMillis': 1200,
            'isUserVisibleColdStart': true,
          },
        );
      });

      test('is reported when collection is on', () async {
        await initFaro();
        binding.firstFrame.complete();
        await pumpEventQueue();

        expect(sent('measurements', 'type'), ['app_startup']);
      });

      test(
        'is not reported when consent came before the first frame',
        () async {
          SharedPreferences.setMockInitialValues({consentKey: false});
          await initFaro();
          Faro().enableDataCollection = true;
          binding.firstFrame.complete();
          await pumpEventQueue();

          expect(sent('measurements', 'type'), isEmpty);
        },
      );
    });

    group('turning collection off and on while work is in flight', () {
      void optOutAndBackIn() {
        Faro().enableDataCollection = false;
        Faro().enableDataCollection = true;
      }

      test('does not send the cold start', () async {
        final appStart = Completer<Map<String, dynamic>?>();
        when(
          () => nativeMethods.getAppStart(),
        ).thenAnswer((_) => appStart.future);
        await initFaro();
        binding.firstFrame.complete();
        await pumpEventQueue();
        verify(() => nativeMethods.getAppStart()).called(1);

        optOutAndBackIn();
        appStart.complete({
          'appStartDurationMillis': 1200,
          'isUserVisibleColdStart': true,
        });
        await pumpEventQueue();

        expect(sent('measurements', 'type'), isEmpty);
      });

      test('does not hand a batch to the remaining transports', () async {
        final first = _HoldingTransport();
        final second = _HoldingTransport();
        Faro().transports = [first, second];
        await initFaro();
        final hold = first.hold = Completer<void>();
        Faro().pushEvent('before_opt_out');
        expect(first.sent.last, contains('before_opt_out'));

        first.hold = null;
        optOutAndBackIn();
        Faro().pushEvent('after_opt_in');
        hold.complete();
        await pumpEventQueue();

        expect(second.sent.join(), contains('after_opt_in'));
        expect(second.sent.join(), isNot(contains('before_opt_out')));
      });

      test('stops a batch of a transport that was replaced', () async {
        final first = _HoldingTransport();
        final second = _HoldingTransport();
        var rate = 1.0;
        Faro().transports = [first, second];
        await Faro().init(
          optionsConfiguration: createConfig(
            batching: false,
            sampling: SamplingFunction((_) => rate),
          ),
        );
        await pumpEventQueue();
        final hold = first.hold = Completer<void>();
        Faro().pushEvent('before_opt_out');
        expect(first.sent.last, contains('before_opt_out'));

        // The new session is not sampled, so it gets another batch transport.
        first.hold = null;
        rate = 0;
        await Faro().resetSession();
        expect(Faro().isSampled, isFalse);
        optOutAndBackIn();
        hold.complete();
        await pumpEventQueue();

        expect(second.sent.join(), isNot(contains('before_opt_out')));
      });

      for (final ios in [true, false]) {
        test('stops sending recovered crashes (iOS: $ios)', () async {
          final reports = Completer<List<String>?>();
          when(
            () => nativeMethods.enableCrashReporter(any()),
          ).thenAnswer((_) async {});
          when(() => nativeMethods.purgeCrashReport()).thenAnswer((_) async {});
          when(
            () => nativeMethods.getCrashReport(),
          ).thenAnswer((_) => reports.future);
          when(
            () => nativeMethods.getSessionRuntimeInfo(
              claimSessionPersistence: any(named: 'claimSessionPersistence'),
            ),
          ).thenAnswer(
            (_) async => {
              'processIdentifier': 'com.example.app',
              'ownsSessionPersistence': true,
            },
          );
          final transport = _HoldingTransport();
          final other = _HoldingTransport();
          Faro()
            ..iosPlatformResolver = (() => ios)
            ..androidPlatformResolver = (() => !ios)
            ..mobilePlatformResolver = (() => true)
            ..transports = [transport, other];
          await Faro().init(
            optionsConfiguration: createConfig(
              batching: false,
              crashReporting: true,
            ),
          );
          await pumpEventQueue();
          final hold = transport.hold = Completer<void>();
          reports.complete([
            for (final name in ['first_crash', 'second_crash'])
              jsonEncode({
                'type': 'SIGABRT',
                'value': name,
                'reason': name,
                'timestamp': ios
                    ? '2026-08-14T12:03:00.000Z'
                    : DateTime.utc(2026, 8, 14).millisecondsSinceEpoch,
                'processName': 'com.example.app',
              }),
          ]);
          await pumpEventQueue();
          expect(transport.sent.last, contains('first_crash'));

          transport.hold = null;
          optOutAndBackIn();
          hold.complete();
          await pumpEventQueue();

          expect(transport.sent.join(), isNot(contains('second_crash')));
          expect(other.sent.join(), isNot(contains('_crash')));
          if (ios) {
            // Kept, it would be sent on the next launch.
            verify(() => nativeMethods.purgeCrashReport()).called(1);
          }
        });
      }
    });

    group('retrying a failed init', () {
      late bool failInit;

      setUp(() {
        failInit = true;
        // Read after the setting is applied, before init completes.
        Faro().mobilePlatformResolver = () {
          if (failInit) throw StateError('init failed');
          return false;
        };
      });

      test('keeps an opt-out made after the failure', () async {
        Faro().enableDataCollection = true;
        await expectLater(initFaro(), throwsStateError);

        Faro().enableDataCollection = false;
        failInit = false;
        await initFaro();

        expect(Faro().enableDataCollection, isFalse);
        expect(await storedConsent(), isFalse);
        expect(requests, isEmpty);
      });

      test('remembers that collection was off', () async {
        Faro().enableDataCollection = false;
        await expectLater(initFaro(), throwsStateError);
        when(() => nativeMethods.getAppStart()).thenAnswer(
          (_) async => <String, dynamic>{
            'appStartDurationMillis': 1200,
            'isUserVisibleColdStart': true,
          },
        );

        Faro().enableDataCollection = true;
        failInit = false;
        await initFaro();
        binding.firstFrame.complete();
        await pumpEventQueue();

        expect(sent('events', 'name'), ['session_start']);
        expect(sent('measurements', 'type'), isEmpty);
      });
    });
  });
}
