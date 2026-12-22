import 'dart:async';
import 'dart:convert';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart' as otel;
import 'package:faro/src/configurations/batch_config.dart';
import 'package:faro/src/configurations/faro_config.dart';
import 'package:faro/src/core/pod.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/native_platform_interaction/faro_native_methods.dart';
import 'package:faro/src/tracing/faro_exporter.dart';
import 'package:faro/src/tracing/faro_user_action_span_processor.dart';
import 'package:faro/src/transport/batch_transport.dart';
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

    FaroConfig createConfig({required bool batching}) => FaroConfig(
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
  });
}
