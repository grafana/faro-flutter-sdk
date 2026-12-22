import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart' as otel;
import 'package:faro/src/configurations/batch_config.dart';
import 'package:faro/src/configurations/dynamic_device_state_config.dart';
import 'package:faro/src/configurations/faro_config.dart';
import 'package:faro/src/configurations/offline_storage_config.dart';
import 'package:faro/src/core/pod.dart';
import 'package:faro/src/data_collection_policy.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/integrations/http_url_redaction_policy.dart';
import 'package:faro/src/integrations/native_integration.dart';
import 'package:faro/src/models/models.dart';
import 'package:faro/src/native_platform_interaction/faro_native_methods.dart';
import 'package:faro/src/offline_transport/collector_outbox.dart';
import 'package:faro/src/offline_transport/internet_connectivity_service.dart';
import 'package:faro/src/offline_transport/offline_transport.dart';
import 'package:faro/src/offline_transport/outbox_lease.dart';
import 'package:faro/src/session/session_manager.dart';
import 'package:faro/src/session/session_persistence.dart';
import 'package:faro/src/tracing/faro_span_context.dart';
import 'package:faro/src/tracing/span.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:faro/src/transport/delivery_result.dart';
import 'package:faro/src/transport/faro_base_transport.dart';
import 'package:faro/src/transport/faro_transport.dart';
import 'package:faro/src/user_actions/telemetry_router.dart';
import 'package:faro/src/util/constants.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

class MockFaroTransport extends Mock implements FaroTransport {}

class MockBatchTransport extends Mock implements BatchTransport {}

class MockBaseTransport extends Mock implements BaseTransport {}

class MockFaroNativeMethods extends Mock implements FaroNativeMethods {}

class MockDataCollectionPolicy extends Mock implements DataCollectionPolicy {}

class MockInternetConnectivityService extends Mock
    implements InternetConnectivityService {}

/// Creates outboxes with a test connectivity service and records them.
class _RecordingOutboxFactory extends CollectorOutboxFactory {
  _RecordingOutboxFactory(this.connectivity);

  final InternetConnectivityService connectivity;
  final List<CollectorOutbox> created = [];
  final List<bool> acceptsNewBatches = [];
  final List<OfflineStorageConfig> configs = [];
  final List<OutboxLease> leases = [];

  @override
  CollectorOutbox create({
    required FaroTransport collector,
    required OfflineStorageConfig config,
    required bool acceptsNewBatches,
    String? processIdentifier,
    OutboxLease lease = const UnsharedOutboxLease(),
    InternetConnectivityService? internetConnectivityService,
    String? internetConnectionCheckerUrl,
  }) {
    final outbox = CollectorOutbox(
      collector: collector,
      config: config,
      acceptsNewBatches: acceptsNewBatches,
      processIdentifier: processIdentifier,
      lease: lease,
      internetConnectivityService: internetConnectivityService ?? connectivity,
    );
    created.add(outbox);
    this.acceptsNewBatches.add(acceptsNewBatches);
    configs.add(config);
    leases.add(lease);
    return outbox;
  }
}

void main() {
  group('RUM Flutter initialization', () {
    const appName = 'TestApp';
    const appVersion = '2.0.3';
    const appEnv = 'Test';
    const apiKey = 'TestAPIKey';
    const appNamespace = 'FlutterApp';

    late MockFaroTransport mockFaroTransport;
    late MockBatchTransport mockBatchTransport;
    late MockBaseTransport mockBaseTransport;
    late MockFaroNativeMethods mockFaroNativeMethods;
    late MockDataCollectionPolicy mockDataCollectionPolicy;

    setUpAll(() {
      registerFallbackValue(
        FaroException('test', 'something', {
          'frames': <Map<String, dynamic>>[],
        }),
      );
      registerFallbackValue(Event('test', attributes: {'test': 'test'}));
      registerFallbackValue(FaroLog('This is a message'));
      registerFallbackValue(Measurement({'test': 123}, 'test'));
      registerFallbackValue(Payload(Meta()));
      registerFallbackValue(BatchConfig());
      registerFallbackValue(Meta());
    });

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      await Faro.resetForTesting();

      // Reset the BatchTransportFactory singleton state
      BatchTransportFactory().reset();

      // Mock SharedPreferences
      SharedPreferences.setMockInitialValues({});
      mockDataCollectionPolicy = MockDataCollectionPolicy();
      when(() => mockDataCollectionPolicy.isEnabled).thenReturn(true);
      when(() => mockDataCollectionPolicy.enable()).thenAnswer((_) async {});
      when(() => mockDataCollectionPolicy.disable()).thenAnswer((_) async {});

      PackageInfo.setMockInitialValues(
        appName: appName,
        packageName: 'com.grafana.example',
        version: appVersion,
        buildNumber: '2',
        buildSignature: 'buildSignature',
      );

      mockFaroTransport = MockFaroTransport();
      when(
        () => mockFaroTransport.collectorUrl,
      ).thenReturn('https://collector.example/collect');
      when(() => mockFaroTransport.apiKey).thenReturn('test-key');
      mockBatchTransport = MockBatchTransport();
      mockBaseTransport = MockBaseTransport();
      mockFaroNativeMethods = MockFaroNativeMethods();

      BatchTransportFactory().setInstance(mockBatchTransport);

      Faro().transports = [mockFaroTransport];
      Faro().nativeChannel = mockFaroNativeMethods;
      Faro().batchTransport = mockBatchTransport;

      when(
        () => mockFaroNativeMethods.enableCrashReporter(any()),
      ).thenAnswer((_) async {});
      when(
        () => mockFaroNativeMethods.getCrashReport(),
      ).thenAnswer((_) async => null);
      when(
        () => mockFaroNativeMethods.purgeCrashReport(),
      ).thenAnswer((_) async {});
      when(
        () => mockFaroNativeMethods.claimOutboxLease(),
      ).thenAnswer((_) async => {'granted': true, 'generation': 1});
      when(
        () => mockFaroNativeMethods.releaseOutboxLease(),
      ).thenAnswer((_) async {});
      when(
        () => mockBatchTransport.addExceptions(any()),
      ).thenAnswer((_) async {});
      when(() => mockBatchTransport.addLog(any())).thenAnswer((_) async {});
      when(() => mockBatchTransport.addEvent(any())).thenAnswer((_) async {});
      when(
        () => mockBatchTransport.addMeasurement(any()),
      ).thenAnswer((_) async {});
      when(
        () => mockBatchTransport.updatePayloadMeta(any()),
      ).thenAnswer((_) async {});
      when(() => mockFaroTransport.send(any())).thenAnswer((_) async {});
      when(() => mockBaseTransport.send(any())).thenAnswer((_) async {});
      when(
        () => mockFaroTransport.sendHistoricalAcknowledged(any()),
      ).thenAnswer((_) async => true);
    });

    Map<String, dynamic> recoveredException() {
      final payload =
          verify(
                () =>
                    mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
              ).captured.single
              as Map<String, dynamic>;
      return (payload['exceptions'] as List).single as Map<String, dynamic>;
    }

    tearDown(() async {
      await Faro.resetForTesting();

      // Clean up the singleton state after each test
      BatchTransportFactory().reset();
    });

    test(
      'HTTP policy is installed before init awaits and follows reset',
      () async {
        FaroConfig config(Set<String> names) => FaroConfig(
          appName: appName,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: null,
          transports: [],
          persistSession: false,
          persistUser: false,
          enableUiActivityMonitoring: false,
          sensitiveHttpQueryParameters: names,
        );
        Set<String> effectiveNames() => pod
            .resolve(httpUrlRedactionPolicyProvider)
            .sensitiveQueryParameters;

        expect(effectiveNames(), contains('token'));
        expect(effectiveNames(), isNot(contains('customer_code')));
        final names = {'customer_code'};
        final options = config(names);
        names.clear();
        final initialization = Faro().init(optionsConfiguration: options);
        // No await: requests started during initialization need protection too.
        expect(effectiveNames(), containsAll(['token', 'customer_code']));
        await initialization;
        await Faro().init(optionsConfiguration: config({'ignored'}));
        expect(effectiveNames(), contains('customer_code'));
        expect(effectiveNames(), isNot(contains('ignored')));
        await Faro().resetSession();
        expect(effectiveNames(), contains('customer_code'));

        await Faro.resetForTesting();
        expect(effectiveNames(), contains('token'));
        expect(effectiveNames(), isNot(contains('customer_code')));
        await Faro().init(optionsConfiguration: config({'checkout_session'}));
        expect(effectiveNames(), containsAll(['token', 'checkout_session']));
        expect(effectiveNames(), isNot(contains('customer_code')));
      },
    );

    for (final enabled in [true, false]) {
      test(
        'without the frame binding, respect refreshRateVitals=$enabled',
        () async {
          Faro().mobilePlatformResolver = () => true;
          pod.overrideProvider(
            nativeIntegrationProvider,
            (_) => NativeIntegration(
              telemetryRouter: pod.resolve(telemetryRouterProvider),
              isAndroid: true,
            ),
          );
          addTearDown(() => pod.removeOverride(nativeIntegrationProvider));
          when(
            () => mockFaroNativeMethods.initFrameMonitoring(
              enabled: any(named: 'enabled'),
            ),
          ).thenAnswer((_) async {});
          await Faro().init(
            optionsConfiguration: FaroConfig(
              appName: appName,
              appEnv: appEnv,
              apiKey: apiKey,
              collectorUrl: null,
              refreshRateVitals: enabled,
              enableFlutterFrameReporting: true,
              cpuUsageVitals: false,
              memoryUsageVitals: false,
              persistSession: false,
            ),
          );
          verify(
            () => mockFaroNativeMethods.initFrameMonitoring(enabled: enabled),
          ).called(1);
          if (!enabled) return;
          for (final method in ['onSlowFrames', 'onFrozenFrame']) {
            await TestDefaultBinaryMessengerBinding
                .instance
                .defaultBinaryMessenger
                .handlePlatformMessage(
                  'faro',
                  const StandardMethodCodec().encodeMethodCall(
                    MethodCall(method, 1),
                  ),
                  (_) {},
                );
          }
          final measurements = verify(
            () => mockBatchTransport.addMeasurement(captureAny()),
          ).captured.cast<Measurement>();
          expect(measurements.map((m) => m.type), [
            'app_frames_rate',
            'app_frozen_frame',
          ]);
        },
      );
    }

    test('init called with no error', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({
        'device_id': 'test-installation-id',
      });
      final rumConfig = FaroConfig(
        appName: appName,
        appVersion: appVersion,
        appEnv: appEnv,
        apiKey: apiKey,
        anrTracking: true,
        cpuUsageVitals: false,
        memoryUsageVitals: false,
        collectorUrl: 'https://some-url.com',
      );

      await Faro().init(optionsConfiguration: rumConfig);

      final app = Faro().meta.app;
      expect(app?.name, rumConfig.appName);
      expect(app?.version, rumConfig.appVersion);
      expect(app?.environment, rumConfig.appEnv);
      expect(app?.installationId, 'test-installation-id');
      expect(Faro().meta.device?.manufacturer, isNotNull);
      expect(Faro().meta.device?.modelIdentifier, isNotNull);
      expect(Faro().meta.device?.modelName, isNotNull);
      expect(Faro().meta.device?.brand, isNotNull);
      expect(Faro().meta.device?.isPhysical, isNotNull);
      expect(Faro().meta.os?.name, isNotNull);
      expect(Faro().meta.os?.version, isNotNull);
      expect(Faro().meta.os?.detail, isNotNull);
      expect(
        Faro().meta.session?.attributes?['device_id'],
        'test-installation-id',
      );
      verify(() => mockBatchTransport.addEvent(any())).called(1);
    });

    group('offline storage after initialization', () {
      const pathChannel = MethodChannel('plugins.flutter.io/path_provider');
      late Directory directory;
      late StreamController<bool> connectivity;
      late MockInternetConnectivityService service;
      late _RecordingOutboxFactory factory;

      CollectorOutbox outbox() => factory.created.single;

      Future<void> initialize({
        OfflineStorageConfig storage = const OfflineStorageConfig(
          enabled: true,
        ),
      }) => Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: null,
          transports: [mockFaroTransport],
          persistSession: false,
          persistUser: false,
          enableUiActivityMonitoring: false,
          offlineStorage: storage,
        ),
      );

      void verifyNothingSent() {
        verifyNever(
          () => mockFaroTransport.sendWithResult(
            any(),
            historical: any(named: 'historical'),
            timeout: any(named: 'timeout'),
          ),
        );
      }

      setUp(() async {
        directory = await Directory.systemTemp.createTemp('faro_init_replay');
        connectivity = StreamController<bool>.broadcast();
        service = MockInternetConnectivityService();
        when(() => service.isOnline).thenReturn(true);
        when(
          () => service.onConnectivityChanged,
        ).thenAnswer((_) => connectivity.stream.distinct());
        factory = _RecordingOutboxFactory(service);
        pod.overrideProvider(collectorOutboxFactoryProvider, (_) => factory);
        when(
          () => mockFaroTransport.sendWithResult(
            any(),
            historical: any(named: 'historical'),
            timeout: any(named: 'timeout'),
          ),
        ).thenAnswer(
          (_) async => const DeliveryResult(DeliveryStatus.accepted),
        );
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, (_) async => directory.path);
        Faro().transports = [];
        await File('${directory.path}/rum_log.json').writeAsString(
          jsonEncode({
            'timestamp': DateTime.now().millisecondsSinceEpoch,
            'payload': {
              'meta': {
                'session': {'id': 'cached-session'},
              },
              'events': [
                {'name': 'cached-event'},
              ],
            },
          }),
        );
      });

      tearDown(() async {
        for (final created in factory.created) {
          await created.dispose();
        }
        pod.removeOverride(collectorOutboxFactoryProvider);
        await connectivity.close();
        Faro().transports = [];
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(pathChannel, null);
        await directory.delete(recursive: true);
      });

      test('attaches the outbox to the primary collector', () async {
        await initialize();
        expect(factory.acceptsNewBatches, [true]);
        expect(collectorOutboxOf(mockFaroTransport), same(outbox()));
      });

      test('replays cached data after init without a network change', () async {
        await initialize();
        await outbox().replayCachedData();
        final sent =
            verify(
                  () => mockFaroTransport.sendWithResult(
                    captureAny(),
                    historical: true,
                    timeout: const Duration(seconds: 30),
                  ),
                ).captured.single
                as Map<String, dynamic>;
        expect(sent['meta']['session']['id'], 'cached-session');
        expect(await (await outbox().storeForTesting).pending(), isEmpty);
        await initialize();
        await outbox().replayCachedData();
        verifyNothingSent();
      });

      test(
        'attempts startup delivery even when the probe says offline',
        () async {
          when(() => service.isOnline).thenReturn(false);
          await initialize();
          await outbox().replayCachedData();
          verify(
            () => mockFaroTransport.sendWithResult(
              any(),
              historical: true,
              timeout: const Duration(seconds: 30),
            ),
          ).called(1);
        },
      );

      test('does not block initialization on delivery', () async {
        final requested = Completer<void>();
        final response = Completer<DeliveryResult>();
        when(
          () => mockFaroTransport.sendWithResult(
            any(),
            historical: any(named: 'historical'),
            timeout: any(named: 'timeout'),
          ),
        ).thenAnswer((_) {
          requested.complete();
          return response.future;
        });
        try {
          await initialize().timeout(const Duration(seconds: 2));
          await requested.future.timeout(const Duration(seconds: 2));
          expect(response.isCompleted, isFalse);
          expect(
            await (await outbox().storeForTesting).pending(),
            hasLength(1),
          );
        } finally {
          response.complete(const DeliveryResult(DeliveryStatus.accepted));
          await outbox().replayCachedData();
        }
      });

      test('early re-enable does not send opted-out data', () async {
        SharedPreferences.setMockInitialValues({
          'faro_enable_data_collection': false,
        });
        await initialize();
        // A consent flow that turns collection back on immediately.
        Faro().enableDataCollection = true;
        await outbox().replayCachedData();
        expect(await (await outbox().storeForTesting).pending(), isEmpty);
        verifyNothingSent();
      });

      test('an opt-out before init discards saved data', () async {
        Faro().enableDataCollection = false;
        await initialize();
        // Turning collection back on must not release the old batch.
        Faro().enableDataCollection = true;
        await outbox().replayCachedData();
        verifyNothingSent();
        expect(await (await outbox().storeForTesting).pending(), isEmpty);
      });

      test('an opt-out while init is running discards saved data', () async {
        final runtimeInfo = Completer<Map<String, dynamic>?>();
        final requested = Completer<void>();
        when(
          () => mockFaroNativeMethods.getSessionRuntimeInfo(
            claimSessionPersistence: any(named: 'claimSessionPersistence'),
          ),
        ).thenAnswer((_) {
          if (!requested.isCompleted) requested.complete();
          return runtimeInfo.future;
        });
        Faro().mobilePlatformResolver = () => true;
        final initializing = initialize();
        await requested.future;
        // The app opts out and back in before init has created the outbox.
        Faro().enableDataCollection = false;
        Faro().enableDataCollection = true;
        runtimeInfo.complete({
          'processIdentifier': 'com.example.app',
          'ownsSessionPersistence': true,
        });
        await initializing;
        await outbox().replayCachedData();
        verifyNothingSent();
        expect(await (await outbox().storeForTesting).pending(), isEmpty);
      });

      test('disabling collection deletes saved batches', () async {
        when(
          () => mockFaroTransport.sendWithResult(
            any(),
            historical: any(named: 'historical'),
            timeout: any(named: 'timeout'),
          ),
        ).thenAnswer(
          (_) async => const DeliveryResult(DeliveryStatus.retryableFailure),
        );
        await initialize();
        await outbox().replayCachedData();
        final store = await outbox().storeForTesting;
        expect(await store.pending(), hasLength(1));

        Faro().enableDataCollection = false;
        // Waits for the purge without starting a drain, which would finish a
        // purge that failed.
        await outbox().dispose();

        final saved = store.directory.listSync().where(
          (entity) => entity.path.endsWith('.batch.json'),
        );
        expect(saved, isEmpty);
        Faro().enableDataCollection = true;
      });

      for (final online in [true, false]) {
        test('discards opted-out cache (online: $online)', () async {
          SharedPreferences.setMockInitialValues({
            'faro_enable_data_collection': false,
          });
          when(() => service.isOnline).thenReturn(online);
          await initialize();
          await outbox().replayCachedData();
          expect(await (await outbox().storeForTesting).pending(), isEmpty);
          verifyNothingSent();
        });
      }

      test(
        'storage off still drains a backlog from an earlier launch',
        () async {
          // An earlier launch with storage on keeps the batch after a
          // temporary failure.
          when(
            () => mockFaroTransport.sendWithResult(
              any(),
              historical: any(named: 'historical'),
              timeout: any(named: 'timeout'),
            ),
          ).thenAnswer(
            (_) async => const DeliveryResult(DeliveryStatus.retryableFailure),
          );
          await initialize();
          await outbox().replayCachedData();
          // Skip the persisted backoff so the next launch sends right away.
          await (await outbox().storeForTesting).writeRetryState(null, 0);
          when(
            () => mockFaroTransport.sendWithResult(
              any(),
              historical: any(named: 'historical'),
              timeout: any(named: 'timeout'),
            ),
          ).thenAnswer(
            (_) async => const DeliveryResult(DeliveryStatus.accepted),
          );
          clearInteractions(mockFaroTransport);

          await Faro.resetForTesting();
          Faro().transports = [];
          await initialize(storage: const OfflineStorageConfig());
          expect(factory.acceptsNewBatches, [true, false]);
          expect(collectorOutboxOf(mockFaroTransport), isNull);
          await factory.created.last.replayCachedData();
          verify(
            () => mockFaroTransport.sendWithResult(
              any(),
              historical: true,
              timeout: const Duration(seconds: 30),
            ),
          ).called(1);
        },
      );

      test('deprecated OfflineTransport turns offline storage on', () async {
        Faro().transports = [
          // ignore: deprecated_member_use_from_same_package
          OfflineTransport(internetConnectivityService: service),
        ];
        await initialize(storage: const OfflineStorageConfig());
        expect(factory.acceptsNewBatches, [true]);
        expect(collectorOutboxOf(mockFaroTransport), same(outbox()));
      });

      group('invalid limits fall back to the defaults', () {
        void expectDefaultLimits(OfflineStorageConfig config) {
          const defaults = OfflineStorageConfig();
          expect(config.maxAge, defaults.maxAge);
          expect(config.maxCount, defaults.maxCount);
          expect(config.maxBytes, defaults.maxBytes);
        }

        // maxCount and maxBytes are also asserted in debug builds, so only
        // maxAge can reach init here. The same fallback covers all three in
        // release builds.
        for (final enabled in [true, false]) {
          test(
            'a zero maxAge does not stop init (enabled: $enabled)',
            () async {
              await initialize(
                storage: OfflineStorageConfig(
                  enabled: enabled,
                  maxAge: Duration.zero,
                ),
              );
              expect(factory.acceptsNewBatches, [enabled]);
              expectDefaultLimits(factory.configs.single);
            },
          );
        }

        test('a negative maxAge does not stop init', () async {
          await initialize(
            storage: const OfflineStorageConfig(
              enabled: true,
              maxAge: Duration(days: -1),
            ),
          );
          expect(factory.acceptsNewBatches, [true]);
          expectDefaultLimits(factory.configs.single);
        });

        test('a zero legacy maxCacheDuration does not stop init', () async {
          Faro().transports = [
            // ignore: deprecated_member_use_from_same_package
            OfflineTransport(
              maxCacheDuration: Duration.zero,
              internetConnectivityService: service,
            ),
          ];
          await initialize(storage: const OfflineStorageConfig());
          expect(factory.acceptsNewBatches, [true]);
          expectDefaultLimits(factory.configs.single);
        });
      });

      test('no outbox without a collector', () async {
        await Faro().init(
          optionsConfiguration: FaroConfig(
            appName: appName,
            appVersion: appVersion,
            appEnv: appEnv,
            apiKey: apiKey,
            collectorUrl: null,
            transports: const <FaroTransport>[],
            persistSession: false,
            persistUser: false,
            enableUiActivityMonitoring: false,
            offlineStorage: const OfflineStorageConfig(enabled: true),
          ),
        );
        expect(factory.created, isEmpty);
      });

      test('reset disposes the outbox', () async {
        await initialize();
        await Faro.resetForTesting();
        expect(collectorOutboxOf(mockFaroTransport), isNull);
      });
    });
    group('session persistence integration', () {
      late Directory temporaryDirectory;
      late SessionPersistenceFactory persistenceFactory;

      FaroConfig createConfig({
        bool persistSession = true,
        bool enableCrashReporting = false,
      }) {
        return FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
          persistSession: persistSession,
          enableCrashReporting: enableCrashReporting,
          transports: const <FaroTransport>[],
        );
      }

      Future<void> seedPersistedSession(String sessionId) async {
        final persistence = await persistenceFactory.create(
          processIdentifier: 'com.example.app',
        );
        final startedAt = DateTime.utc(2026, 8, 11, 12);
        persistence.record(
          SessionState(
            currentSessionId: sessionId,
            previousSessionId: null,
            startedAt: startedAt,
            lastActivityAt: startedAt,
          ),
          isSampled: true,
          immediate: true,
        );
        await persistence.flush();
      }

      void stubRuntimeInfo({required bool ownsPersistence}) {
        when(
          () => mockFaroNativeMethods.getSessionRuntimeInfo(
            claimSessionPersistence: true,
          ),
        ).thenAnswer(
          (_) async => <String, dynamic>{
            'processIdentifier': 'com.example.app',
            'ownsSessionPersistence': ownsPersistence,
          },
        );
      }

      setUp(() async {
        temporaryDirectory = await Directory.systemTemp.createTemp(
          'faro-init-session-persistence-',
        );
        persistenceFactory = SessionPersistenceFactory(
          applicationSupportDirectory: () async => temporaryDirectory,
        );
        Faro().mobilePlatformResolver = () => true;
        Faro().sessionPersistenceFactory = persistenceFactory;
      });

      tearDown(() {
        if (temporaryDirectory.existsSync()) {
          temporaryDirectory.deleteSync(recursive: true);
        }
      });

      test('loads, links, and replaces the prior cold-start record', () async {
        await seedPersistedSession('persisted-session');
        stubRuntimeInfo(ownsPersistence: true);

        await Faro().init(optionsConfiguration: createConfig());

        final currentSessionId = Faro().meta.session?.id;
        expect(currentSessionId, isNot('persisted-session'));
        expect(
          Faro().meta.session?.attributes?['previousSession'],
          'persisted-session',
        );
        expect(
          Faro().meta.session?.attributes?['process_name'],
          'com.example.app',
        );
        expect(Faro().meta.session?.attributes?['dart_isolate_name'], 'main');

        final persistence = await persistenceFactory.create(
          processIdentifier: 'com.example.app',
        );
        final stored = await persistence.load();
        expect(stored?.currentSessionId, currentSessionId);
        expect(stored?.previousSessionId, 'persisted-session');
        expect(stored?.isSampled, isTrue);
      });

      test('an opt-out at launch does not link the prior session', () async {
        await seedPersistedSession('persisted-session');
        stubRuntimeInfo(ownsPersistence: true);

        Faro().enableDataCollection = false;
        await Faro().init(optionsConfiguration: createConfig());
        Faro().enableDataCollection = true;
        final sessionId = Faro().meta.session?.id;

        expect(
          Faro().meta.session?.attributes,
          isNot(contains('previousSession')),
        );
        // Reset waits for the queued session write.
        await Faro.resetForTesting();
        final persistence = await persistenceFactory.create(
          processIdentifier: 'com.example.app',
        );
        final stored = await persistence.load();
        expect(stored?.currentSessionId, sessionId);
        expect(stored?.previousSessionId, isNull);
      });

      test('explicit reset replaces the persisted session record', () async {
        stubRuntimeInfo(ownsPersistence: true);
        await Faro().init(optionsConfiguration: createConfig());
        final initialSessionId = Faro().meta.session?.id;

        await Faro().resetSession();

        final currentSessionId = Faro().meta.session?.id;
        final persistence = await persistenceFactory.create(
          processIdentifier: 'com.example.app',
        );
        final stored = await persistence.load();
        expect(currentSessionId, isNot(initialSessionId));
        expect(stored?.currentSessionId, currentSessionId);
        expect(stored?.previousSessionId, initialSessionId);
        expect(stored?.isSampled, Faro().isSampled);
      });

      group('crash context at session start', () {
        Future<PersistedSessionRecord?> storedCurrentSession() async {
          final persistence = await persistenceFactory.create(
            processIdentifier: 'com.example.app',
          );
          return persistence.load();
        }

        test('stores the static meta snapshot', () async {
          stubRuntimeInfo(ownsPersistence: true);

          await Faro().init(optionsConfiguration: createConfig());

          final stored = await storedCurrentSession();
          expect(
            stored?.metaSnapshot,
            containsPair('app', isA<Map<String, dynamic>>()),
          );
          expect(stored?.metaSnapshot, contains('sdk'));
        });

        test('stores nothing while data collection is disabled', () async {
          SharedPreferences.setMockInitialValues({
            'faro_enable_data_collection': false,
          });
          stubRuntimeInfo(ownsPersistence: true);

          await Faro().init(optionsConfiguration: createConfig());

          final stored = await storedCurrentSession();
          expect(stored, isNotNull);
          expect(stored?.metaSnapshot, isNull);
          expect(stored?.dynamicDeviceState, isNull);
        });
      });

      group('recovered crash static meta', () {
        const snapshot = <String, dynamic>{
          'sdk': {'name': 'faro-flutter-sdk', 'version': '0.1.0'},
          'app': {
            'name': 'Crashed App',
            'version': '1.0.0',
            'environment': 'prod',
          },
          'os': {'name': 'Android', 'version': '13'},
          'device': {'model_name': 'Old Phone'},
        };
        final androidCrash = json.encode({
          'reason': 'CRASH',
          'status': 0,
          'description': 'Native crash',
          'timestamp': '1786710000000',
          'importance': 100,
          'processName': 'com.example.app',
        });

        PersistedSessionRecord crashedSession(Map<String, dynamic>? snapshot) {
          return PersistedSessionRecord(
            currentSessionId: 'crashed-session',
            previousSessionId: null,
            startedAt: DateTime.utc(2026, 8, 14, 12),
            lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
            isSampled: true,
            metaSnapshot: snapshot,
          );
        }

        Map<String, dynamic> sentMeta() {
          final payload =
              verify(
                    () => mockFaroTransport.sendHistoricalAcknowledged(
                      captureAny(),
                    ),
                  ).captured.single
                  as Map<String, dynamic>;
          return payload['meta'] as Map<String, dynamic>;
        }

        setUp(() {
          Faro().meta.app = App(
            name: 'Relaunch App',
            version: '2.0.0',
            environment: 'prod',
          );
          Faro().meta.os = Os(name: 'Android', version: '14');
          Faro().meta.device = Device(modelName: 'New Phone');
          Faro().meta.sdk = Sdk('faro-flutter-sdk', '0.2.0');
        });

        test('a crash carries the meta of the crashed process', () async {
          await Faro().reportAndroidCrashesForTesting([
            androidCrash,
          ], recoveredSession: crashedSession(snapshot));

          final meta = sentMeta();
          expect(meta['app'], containsPair('version', '1.0.0'));
          expect(meta['app'], containsPair('name', 'Crashed App'));
          expect(meta['os'], containsPair('version', '13'));
          expect(meta['device'], containsPair('model_name', 'Old Phone'));
          expect(meta['sdk'], containsPair('version', '0.1.0'));
        });

        test('an iOS crash carries it too', () async {
          await Faro().reportIOSCrashesForTesting([
            json.encode({
              'type': 'SIGSEGV',
              'value': 'Application crash',
              'timestamp': '2026-08-14T12:03:00.000Z',
            }),
          ], recoveredSession: crashedSession(snapshot));

          expect(sentMeta()['app'], containsPair('version', '1.0.0'));
        });

        test('a session from an older SDK falls back to this launch', () async {
          await Faro().reportAndroidCrashesForTesting([
            androidCrash,
          ], recoveredSession: crashedSession(null));

          final meta = sentMeta();
          expect(meta['app'], containsPair('version', '2.0.0'));
          expect(meta['os'], containsPair('version', '14'));
        });

        test('an unreadable snapshot falls back to this launch', () async {
          await Faro().reportAndroidCrashesForTesting([
            androidCrash,
          ], recoveredSession: crashedSession({'app': 'broken', 'os': 3}));

          expect(sentMeta()['app'], containsPair('version', '2.0.0'));
        });

        test('a readable part stays when another one is unreadable', () async {
          await Faro().reportAndroidCrashesForTesting(
            [androidCrash],
            recoveredSession: crashedSession({
              'app': {'name': 'Crashed App', 'version': '1.0.0'},
              'os': 3,
            }),
          );

          final meta = sentMeta();
          expect(meta['app'], containsPair('version', '1.0.0'));
          expect(meta, isNot(contains('os')));
        });

        test('the shared meta of this launch stays untouched', () async {
          await Faro().reportAndroidCrashesForTesting([
            androidCrash,
          ], recoveredSession: crashedSession(snapshot));

          expect(Faro().meta.app?.version, '2.0.0');
          expect(Faro().meta.os?.version, '14');
        });
      });

      group('recovered crash device state', () {
        final crashTime = DateTime.utc(2026, 8, 11, 12, 5);

        Future<void> seedWithDeviceState() async {
          final persistence = await persistenceFactory.create(
            processIdentifier: 'com.example.app',
          );
          final startedAt = DateTime.utc(2026, 8, 11, 12);
          persistence.record(
            SessionState(
              currentSessionId: 'persisted-session',
              previousSessionId: null,
              startedAt: startedAt,
              lastActivityAt: startedAt,
            ),
            isSampled: true,
            immediate: true,
            dynamicDeviceState: const {
              'batteryLevel': 12,
              'thermalState': 'serious',
              'connectionType': 'cell',
            },
          );
          await persistence.flush();
        }

        Future<PersistedSessionRecord> storedSeededSession() async {
          final persistence = await persistenceFactory.create(
            processIdentifier: 'com.example.app',
          );
          final history = await persistence.loadHistory();
          return history.firstWhere(
            (record) => record.currentSessionId == 'persisted-session',
          );
        }

        final androidCrash = json.encode({
          'reason': 'CRASH',
          'status': 0,
          'description': 'Native crash',
          'timestamp': '${crashTime.millisecondsSinceEpoch}',
          'importance': 100,
          'processName': 'com.example.app',
        });

        void stubAndroidCrash() {
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => false;
          Faro().androidPlatformResolver = () => true;
          when(
            () => mockFaroNativeMethods.getCrashReport(),
          ).thenAnswer((_) async => <String>[androidCrash]);
        }

        test('is sent after a relaunch, then dropped from the store', () async {
          await seedWithDeviceState();
          stubRuntimeInfo(ownsPersistence: true);
          await Faro().init(optionsConfiguration: createConfig());
          final seededSession = await storedSeededSession();

          // Awaited rather than left to init(), so the store is read only
          // after the SDK's write. On Windows a read during the write makes
          // the SDK's rename of the file fail.
          await Faro().reportAndroidCrashesForTesting(
            [androidCrash],
            recoveredSessions: [seededSession],
            processIdentifier: 'com.example.app',
          );

          final payload =
              verify(
                    () => mockFaroTransport.sendHistoricalAcknowledged(
                      captureAny(),
                    ),
                  ).captured.single
                  as Map<String, dynamic>;
          expect(payload['meta']['session']['id'], 'persisted-session');
          expect(
            payload['meta']['device'],
            allOf(
              containsPair('battery_level', 12),
              containsPair('thermal_state', 'serious'),
            ),
          );
          expect(payload['meta']['network'], {'connection_type': 'cell'});

          expect((await storedSeededSession()).dynamicDeviceState, isNull);
        });

        test(
          'init reads the Android crash and sends the stored state',
          () async {
            await seedWithDeviceState();
            stubAndroidCrash();
            // Not accepted, so the SDK writes nothing to the store after the
            // send, and this test never touches the file while it is written.
            when(
              () => mockFaroTransport.sendHistoricalAcknowledged(any()),
            ).thenAnswer((_) async => false);

            await Faro().init(
              optionsConfiguration: createConfig(enableCrashReporting: true),
            );
            await untilCalled(
              () => mockFaroTransport.sendHistoricalAcknowledged(any()),
            );

            verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
            final payload =
                verify(
                      () => mockFaroTransport.sendHistoricalAcknowledged(
                        captureAny(),
                      ),
                    ).captured.single
                    as Map<String, dynamic>;
            expect(payload['meta']['session']['id'], 'persisted-session');
            expect(
              payload['meta']['device'],
              containsPair('battery_level', 12),
            );
          },
        );

        test('stays stored when the crash is not accepted', () async {
          await seedWithDeviceState();
          stubAndroidCrash();
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;
          when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
            (_) async => <String>[
              json.encode({
                'type': 'SIGSEGV',
                'value': 'Application crash',
                'timestamp': crashTime.toIso8601String(),
              }),
            ],
          );
          when(
            () => mockFaroTransport.sendHistoricalAcknowledged(any()),
          ).thenAnswer((_) async => false);

          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );
          await untilCalled(
            () => mockFaroTransport.sendHistoricalAcknowledged(any()),
          );
          await pumpEventQueue();

          await Faro().resetSession();
          expect(
            (await storedSeededSession()).dynamicDeviceState,
            containsPair('batteryLevel', 12),
          );
          verifyNever(() => mockFaroNativeMethods.purgeCrashReport());
        });
      });

      test('disabling persistence clears the owned record', () async {
        await seedPersistedSession('persisted-session');
        stubRuntimeInfo(ownsPersistence: true);

        await Faro().init(
          optionsConfiguration: createConfig(persistSession: false),
        );

        final persistence = await persistenceFactory.create(
          processIdentifier: 'com.example.app',
        );
        expect(await persistence.load(), isNull);
        expect(
          Faro().meta.session?.attributes?.containsKey('previousSession'),
          isFalse,
        );
      });

      test(
        'iOS skips an unmatched crash when session persistence is active',
        () async {
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;
          when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
            (_) async => <String>[
              json.encode({
                'type': 'SIGSEGV',
                'value': 'Application crash',
                'timestamp': '2026-08-14T12:03:00.000Z',
              }),
            ],
          );

          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );

          final config = verify(
            () => mockFaroNativeMethods.enableCrashReporter(captureAny()),
          ).captured.single;
          expect(config, isEmpty);
          verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
          await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());
          verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
          verifyNever(
            () => mockFaroTransport.sendHistoricalAcknowledged(any()),
          );
          verifyNever(() => mockBatchTransport.addExceptions(any()));
        },
      );

      test('iOS enables crash recovery only once', () async {
        stubRuntimeInfo(ownsPersistence: true);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;

        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );
        await Faro().enableCrashReporter(
          app: App(name: appName, version: appVersion, environment: appEnv),
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        );
        await Faro().enableCrashReporter(
          app: App(name: appName, version: appVersion, environment: appEnv),
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        );

        verify(
          () => mockFaroNativeMethods.enableCrashReporter(any()),
        ).called(1);
        verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
      });

      test(
        'an iOS pre-init call does not suppress configured recovery',
        () async {
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;
          Faro().nativeChannel = null;

          await Faro().enableCrashReporter(
            app: App(name: appName, version: appVersion, environment: appEnv),
            apiKey: apiKey,
            collectorUrl: 'https://some-url.com',
          );
          Faro().nativeChannel = mockFaroNativeMethods;
          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );
          await untilCalled(() => mockFaroNativeMethods.getCrashReport());

          verify(
            () => mockFaroNativeMethods.enableCrashReporter(any()),
          ).called(1);
          verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
        },
      );

      test(
        'iOS keeps the crash fallback when persistence is disabled',
        () async {
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;
          when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
            (_) async => <String>[
              json.encode({
                'type': 'SIGABRT',
                'value': 'Application crash',
                'timestamp': '2026-08-14T12:03:00.000Z',
              }),
            ],
          );

          await Faro().init(
            optionsConfiguration: createConfig(
              persistSession: false,
              enableCrashReporting: true,
            ),
          );

          final config = verify(
            () => mockFaroNativeMethods.enableCrashReporter(captureAny()),
          ).captured.single;
          expect(config, isEmpty);
          verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
          verify(
            () => mockFaroTransport.sendHistoricalAcknowledged(any()),
          ).called(1);
          verifyNever(() => mockBatchTransport.addExceptions(any()));
          await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());
          verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
        },
      );

      test('iOS retains the pending crash when delivery is rejected', () async {
        final deliveryStarted = Completer<void>();
        final deliveryResult = Completer<bool>();
        stubRuntimeInfo(ownsPersistence: true);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;
        when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
          (_) async => <String>[
            json.encode({
              'type': 'SIGABRT',
              'value': 'Application crash',
              'timestamp': '2026-08-14T12:03:00.000Z',
            }),
          ],
        );
        when(
          () => mockFaroTransport.sendHistoricalAcknowledged(any()),
        ).thenAnswer((_) {
          deliveryStarted.complete();
          return deliveryResult.future;
        });
        Faro().transports = <BaseTransport>[mockFaroTransport];

        await Faro().init(
          optionsConfiguration: createConfig(
            persistSession: false,
            enableCrashReporting: true,
          ),
        );

        await deliveryStarted.future;
        deliveryResult.complete(false);
        await Future<void>.delayed(Duration.zero);
        verifyNever(() => mockFaroNativeMethods.purgeCrashReport());
      });

      test('iOS non-owner does not consume the pending crash', () async {
        stubRuntimeInfo(ownsPersistence: false);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;

        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );

        verify(
          () => mockFaroNativeMethods.enableCrashReporter(any()),
        ).called(1);
        verifyNever(() => mockFaroNativeMethods.getCrashReport());
        verifyNever(() => mockFaroNativeMethods.purgeCrashReport());
      });

      test('Android non-owner does not consume the pending crash', () async {
        stubRuntimeInfo(ownsPersistence: false);
        Faro().iosPlatformResolver = () => false;
        Faro().androidPlatformResolver = () => true;

        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );

        verifyNever(() => mockFaroNativeMethods.getCrashReport());
      });

      test(
        'an Android engine without session ownership saves batches',
        () async {
          stubRuntimeInfo(ownsPersistence: false);
          Faro().iosPlatformResolver = () => false;
          Faro().androidPlatformResolver = () => true;

          final service = MockInternetConnectivityService();
          when(
            () => service.onConnectivityChanged,
          ).thenAnswer((_) => const Stream<bool>.empty());
          final factory = _RecordingOutboxFactory(service);
          pod.overrideProvider(collectorOutboxFactoryProvider, (_) => factory);
          addTearDown(() => pod.removeOverride(collectorOutboxFactoryProvider));

          await Faro().init(
            optionsConfiguration: FaroConfig(
              appName: appName,
              appVersion: appVersion,
              appEnv: appEnv,
              apiKey: apiKey,
              collectorUrl: 'https://some-url.com',
              transports: const <FaroTransport>[],
              offlineStorage: const OfflineStorageConfig(enabled: true),
            ),
          );

          final collector = Faro().transports.whereType<FaroTransport>().single;
          expect(collectorOutboxOf(collector), isNotNull);
          // Without it, two engines could deliver the same batch.
          expect(factory.leases.single, isA<NativeOutboxLease>());
        },
      );

      test('Android recovery stops when runtime info is unavailable', () async {
        when(
          () => mockFaroNativeMethods.getSessionRuntimeInfo(
            claimSessionPersistence: true,
          ),
        ).thenAnswer((_) async => null);
        Faro().iosPlatformResolver = () => false;
        Faro().androidPlatformResolver = () => true;

        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );

        verifyNever(() => mockFaroNativeMethods.getCrashReport());
      });

      test(
        'iOS recovery falls back when runtime info is unavailable',
        () async {
          when(
            () => mockFaroNativeMethods.getSessionRuntimeInfo(
              claimSessionPersistence: true,
            ),
          ).thenAnswer((_) async => null);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;
          when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
            (_) async => <String>[
              json.encode({
                'type': 'SIGABRT',
                'value': 'Application crash',
                'timestamp': '2026-08-14T12:03:00.000Z',
              }),
            ],
          );

          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );

          verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
          await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());
          verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
        },
      );

      test(
        'iOS discards an opted-out crash when collection is re-enabled',
        () async {
          final enableStarted = Completer<void>();
          final enableResult = Completer<void>();
          when(
            () => mockFaroNativeMethods.enableCrashReporter(any()),
          ).thenAnswer((_) {
            enableStarted.complete();
            return enableResult.future;
          });
          SharedPreferences.setMockInitialValues({
            'faro_enable_data_collection': false,
          });
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;

          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );

          await enableStarted.future;
          Faro().enableDataCollection = true;
          enableResult.complete();
          await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());

          verifyNever(() => mockFaroNativeMethods.getCrashReport());
          verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
        },
      );

      test(
        'iOS discards a crash when collection is disabled during setup',
        () async {
          final enableStarted = Completer<void>();
          final enableResult = Completer<void>();
          when(
            () => mockFaroNativeMethods.enableCrashReporter(any()),
          ).thenAnswer((_) {
            enableStarted.complete();
            return enableResult.future;
          });
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => true;
          Faro().androidPlatformResolver = () => false;

          await Faro().init(
            optionsConfiguration: createConfig(enableCrashReporting: true),
          );

          await enableStarted.future;
          Faro().enableDataCollection = false;
          enableResult.complete();
          await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());

          verifyNever(() => mockFaroNativeMethods.getCrashReport());
          verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
        },
      );

      test('iOS discards a crash after an opt-out before init', () async {
        stubRuntimeInfo(ownsPersistence: true);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;

        Faro().enableDataCollection = false;
        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );
        await pumpEventQueue();

        verifyNever(() => mockFaroNativeMethods.getCrashReport());
        verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
      });

      group('Android crash from before consent', () {
        late Completer<List<String>?> crashReports;

        setUp(() {
          crashReports = Completer<List<String>?>();
          stubRuntimeInfo(ownsPersistence: true);
          Faro().iosPlatformResolver = () => false;
          Faro().androidPlatformResolver = () => true;
          when(
            () => mockFaroNativeMethods.getCrashReport(),
          ).thenAnswer((_) => crashReports.future);
        });

        Future<void> initWithPendingCrash({VoidCallback? afterInit}) async {
          await Faro().init(
            optionsConfiguration: createConfig(
              persistSession: false,
              enableCrashReporting: true,
            ),
          );
          afterInit?.call();
          crashReports.complete([
            json.encode({
              'reason': 'CRASH',
              'status': 1,
              'timestamp': DateTime.utc(2026, 8, 14, 12).millisecondsSinceEpoch,
              'processName': 'com.example.app',
            }),
          ]);
          await pumpEventQueue();
        }

        void verifyCrashSent(int times) {
          if (times == 0) {
            verifyNever(
              () => mockFaroTransport.sendHistoricalAcknowledged(any()),
            );
            return;
          }
          verify(
            () => mockFaroTransport.sendHistoricalAcknowledged(any()),
          ).called(times);
        }

        test('is sent when collection is on', () async {
          await initWithPendingCrash();

          verifyCrashSent(1);
        });

        test('is not sent after an opt-out before init', () async {
          Faro().enableDataCollection = false;
          await initWithPendingCrash();

          verifyCrashSent(0);
        });

        test('is not sent when collection is re-enabled', () async {
          SharedPreferences.setMockInitialValues({
            'faro_enable_data_collection': false,
          });
          await initWithPendingCrash(
            afterInit: () => Faro().enableDataCollection = true,
          );

          verifyCrashSent(0);
        });
      });

      test('iOS retains the pending crash when purge fails', () async {
        stubRuntimeInfo(ownsPersistence: true);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;
        when(() => mockFaroNativeMethods.getCrashReport()).thenAnswer(
          (_) async => <String>[
            json.encode({
              'type': 'SIGABRT',
              'value': 'Application crash',
              'timestamp': '2026-08-14T12:03:00.000Z',
            }),
          ],
        );
        when(
          () => mockFaroNativeMethods.purgeCrashReport(),
        ).thenThrow(StateError('purge failed'));

        await Faro().init(
          optionsConfiguration: createConfig(
            persistSession: false,
            enableCrashReporting: true,
          ),
        );

        await untilCalled(() => mockFaroNativeMethods.purgeCrashReport());
        await Future<void>.delayed(Duration.zero);
        verify(
          () => mockFaroTransport.sendHistoricalAcknowledged(any()),
        ).called(1);
        verify(() => mockFaroNativeMethods.purgeCrashReport()).called(1);
      });

      test(
        'a non-owner stays in memory and preserves the owned record',
        () async {
          await seedPersistedSession('persisted-session');
          stubRuntimeInfo(ownsPersistence: false);

          await Faro().init(optionsConfiguration: createConfig());

          final persistence = await persistenceFactory.create(
            processIdentifier: 'com.example.app',
          );
          expect(
            (await persistence.load())?.currentSessionId,
            'persisted-session',
          );
          expect(
            Faro().meta.session?.attributes?.containsKey('previousSession'),
            isFalse,
          );
        },
      );

      test('storage failures fall back to an unlinked session', () async {
        stubRuntimeInfo(ownsPersistence: true);
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;
        Faro().sessionPersistenceFactory = SessionPersistenceFactory(
          applicationSupportDirectory: () =>
              Future<Directory>.error(StateError('storage unavailable')),
        );

        await Faro().init(
          optionsConfiguration: createConfig(enableCrashReporting: true),
        );

        expect(Faro().meta.session?.id, isNotEmpty);
        expect(
          Faro().meta.session?.attributes?.containsKey('previousSession'),
          isFalse,
        );
        verify(
          () => mockFaroNativeMethods.enableCrashReporter(any()),
        ).called(1);
        verify(() => mockFaroNativeMethods.getCrashReport()).called(1);
      });
    });

    test('pre-init no-op tracing does not prevent later init', () async {
      Faro().startSpanManual('preinit-span').end();

      await Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        ),
      );

      final app = Faro().meta.app;
      expect(app?.name, appName);
      verify(() => mockBatchTransport.addEvent(any())).called(1);
    });

    test('resetSession before init leaves the session unchanged', () async {
      final initialSessionId = Faro().meta.session?.id;

      await Faro().resetSession();

      expect(Faro().meta.session?.id, initialSessionId);
      verifyNever(() => mockBatchTransport.addEvent(any()));
    });

    test('resetForTesting clears OpenTelemetry global state', () async {
      await Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        ),
      );
      expect(otel.OTelFactory.otelFactory, isNotNull);

      await Faro.resetForTesting();

      expect(otel.OTelFactory.otelFactory, isNull);
    });

    test('uses Faro instrumentation scope for spans', () async {
      await Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        ),
      );

      final span = Faro().startSpanManual('scope-test') as InternalSpan;
      addTearDown(span.end);

      final instrumentationScope = span.otelSpan.instrumentationScope;
      expect(instrumentationScope.name, FaroConstants.sdkName);
      expect(instrumentationScope.version, FaroConstants.sdkVersion);
    });

    test('subsequent init calls are ignored', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final initialConfig = FaroConfig(
        appName: appName,
        appVersion: appVersion,
        appEnv: appEnv,
        apiKey: apiKey,
        collectorUrl: 'https://some-url.com',
      );
      final secondConfig = FaroConfig(
        appName: 'SecondApp',
        appVersion: '9.9.9',
        appEnv: 'SecondEnv',
        apiKey: 'SecondKey',
        collectorUrl: 'https://other-url.com',
      );

      await Faro().init(optionsConfiguration: initialConfig);
      clearInteractions(mockBatchTransport);

      await Faro().init(optionsConfiguration: secondConfig);

      final app = Faro().meta.app;
      expect(app?.name, initialConfig.appName);
      expect(app?.version, initialConfig.appVersion);
      expect(app?.environment, initialConfig.appEnv);
      verifyNever(() => mockBatchTransport.addEvent(any()));
    });

    test('set App Meta data', () {
      Faro().setAppMeta(
        appName: appName,
        appEnv: appEnv,
        appVersion: appVersion,
        namespace: appNamespace,
      );
      expect(Faro().meta.app?.name, appName);
      expect(Faro().meta.app?.environment, appEnv);
      expect(Faro().meta.app?.version, appVersion);
    });

    test('set App Meta data preserves installationId', () {
      Faro().setAppMeta(
        appName: appName,
        appEnv: appEnv,
        appVersion: appVersion,
        namespace: appNamespace,
        installationId: 'install-id',
      );

      Faro().setAppMeta(
        appName: 'UpdatedApp',
        appEnv: appEnv,
        appVersion: appVersion,
        namespace: appNamespace,
      );

      expect(Faro().meta.app?.name, 'UpdatedApp');
      expect(Faro().meta.app?.installationId, 'install-id');
    });

    test('set user meta data ', () async {
      await Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        ),
      );
      // ignore: deprecated_member_use_from_same_package
      Faro().setUserMeta(
        userId: 'testuserid',
        userName: 'testusername',
        userEmail: 'testusermail@example.com',
      );
      await Future<void>.delayed(Duration.zero);
      expect(Faro().meta.user?.id, 'testuserid');
      expect(Faro().meta.user?.username, 'testusername');
      expect(Faro().meta.user?.email, 'testusermail@example.com');
    });

    test('set user with setUser', () async {
      await Faro().init(
        optionsConfiguration: FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
        ),
      );
      await Faro().setUser(
        const FaroUser(
          id: 'testuserid2',
          username: 'testusername2',
          email: 'testusermail2@example.com',
        ),
      );
      expect(Faro().meta.user?.id, 'testuserid2');
      expect(Faro().meta.user?.username, 'testusername2');
      expect(Faro().meta.user?.email, 'testusermail2@example.com');
    });

    test('set view meta data ', () {
      Faro().setViewMeta(name: 'Testview');
      expect(Faro().meta.view?.name, 'Testview');
    });

    test('send custom event', () {
      const eventName = 'TestEvent';
      const eventAttributes = {'testkey': 'testvalue'};
      Faro().pushEvent(eventName, attributes: eventAttributes);
      verify(() => mockBatchTransport.addEvent(any())).called(1);
    });

    test('send custom log', () {
      const logMessage = 'Log Message';
      const logContext = {'testkey': 'testvalue'};
      const spanContext = FaroSpanContext(
        traceId: 'testtraceid',
        spanId: 'testspanid',
      );
      Faro().pushLog(
        logMessage,
        level: LogLevel.info,
        context: logContext,
        spanContext: spanContext,
      );
      verify(() => mockBatchTransport.addLog(any())).called(1);
    });

    test('send Error Logs', () {
      final flutterErrorDetails = FlutterErrorDetails(
        exception: FlutterError('Test Error'),
      );
      const errorType = 'flutter_error';
      Faro().pushError(
        type: errorType,
        value: flutterErrorDetails.exception.toString(),
        stacktrace: flutterErrorDetails.stack,
      );
      final capturedException =
          verify(
                () => mockBatchTransport.addExceptions(captureAny()),
              ).captured.single
              as FaroException;
      expect(capturedException.fatal, isFalse);
    });

    test('send fatal Error Logs', () {
      Faro().pushError(type: 'crash', value: 'Native crash', fatal: true);
      final capturedException =
          verify(
                () => mockBatchTransport.addExceptions(captureAny()),
              ).captured.single
              as FaroException;
      expect(capturedException.fatal, isTrue);
    });

    group('with an outbox on the primary collector', () {
      late CollectorOutbox outbox;

      setUp(() {
        final connectivity = MockInternetConnectivityService();
        when(
          () => connectivity.onConnectivityChanged,
        ).thenAnswer((_) => const Stream<bool>.empty());
        when(() => mockFaroTransport.send(any())).thenAnswer((_) async {});
        outbox = CollectorOutbox(
          collector: mockFaroTransport,
          config: const OfflineStorageConfig(enabled: true),
          internetConnectivityService: connectivity,
        );
        Faro().transports = [mockFaroTransport, mockBaseTransport];
      });

      tearDown(() => outbox.dispose());

      test('Android recovered crash is saved in the outbox', () async {
        await Faro().reportAndroidCrashesForTesting([
          jsonEncode({
            'reason': 'CRASH',
            'timestamp': '1749080960296',
            'trace': 'original trace',
          }),
        ]);
        // FaroTransport.send saves it, or makes one direct attempt.
        final payload =
            verify(() => mockFaroTransport.send(captureAny())).captured.single
                as Map<String, dynamic>;
        final exception =
            (payload['exceptions'] as List).single as Map<String, dynamic>;
        expect(exception['context']['stacktrace'], 'original trace');
        verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
        verify(() => mockBaseTransport.send(any())).called(1);
      });

      test('iOS recovered crash bypasses the outbox', () async {
        Faro().iosPlatformResolver = () => true;
        Faro().androidPlatformResolver = () => false;
        when(
          () => mockFaroTransport.sendHistoricalAcknowledged(any()),
        ).thenAnswer((_) async => true);
        final accepted = await Faro().reportIOSCrashesForTesting([
          json.encode({
            'type': 'SIGSEGV',
            'value': 'Application crash',
            'timestamp': '2026-08-14T12:03:00.000Z',
          }),
        ]);
        expect(accepted, isTrue);
        verify(
          () => mockFaroTransport.sendHistoricalAcknowledged(any()),
        ).called(1);
        verifyNever(() => mockFaroTransport.send(any()));
      });
    });

    test('native Android crash forwards the captured trace', () async {
      const nativeTrace = '''
java.lang.NullPointerException: test crash
    at com.example.MainActivity.crash(MainActivity.kt:42)
''';
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'trace': nativeTrace,
        'timestamp': '1749080960296',
        'importance': 100,
        'processName': 'com.example.app',
      });

      await Faro().reportAndroidCrashesForTesting([crashReport]);

      final capturedException = recoveredException();
      expect(capturedException['fatal'], isTrue);
      expect(capturedException['context']['stacktrace'], nativeTrace);
    });

    test('native Android crash carries no dynamic device state', () async {
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'timestamp': '1749080960296',
        'importance': 100,
        'processName': 'com.example.app',
      });

      await Faro().reportAndroidCrashesForTesting([crashReport]);

      final payload =
          verify(
                () =>
                    mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
              ).captured.single
              as Map<String, dynamic>;
      expect(payload['meta'], isNot(contains('network')));
      expect(payload['meta']['device'], isNot(contains('battery_level')));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    group('recovered crash device state', () {
      const storedState = <String, dynamic>{
        'batteryLevel': 12,
        'isCharging': false,
        'lowPowerMode': true,
        'thermalState': 'serious',
        'connectionType': 'cell',
        'connectionSubtype': 'lte',
        'carrierName': 'Example Mobile',
      };

      PersistedSessionRecord crashedSession({Object? state = storedState}) {
        return PersistedSessionRecord(
          currentSessionId: 'crashed-session',
          previousSessionId: null,
          startedAt: DateTime.utc(2026, 8, 14, 12),
          lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
          isSampled: true,
          dynamicDeviceState: state as Map<String, dynamic>?,
        );
      }

      final androidCrash = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'timestamp': '1786710000000',
        'importance': 100,
        'processName': 'com.example.app',
      });
      final iosCrash = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      Map<String, dynamic> sentPayload() {
        return verify(
              () => mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
            ).captured.single
            as Map<String, dynamic>;
      }

      test('an Android crash carries the last known values', () async {
        await Faro().reportAndroidCrashesForTesting([
          androidCrash,
        ], recoveredSession: crashedSession());

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta['device'], {
          'battery_level': 12,
          'is_charging': false,
          'low_power_mode': true,
          'thermal_state': 'serious',
        });
        expect(meta['network'], {
          'connection_type': 'cell',
          'connection_subtype': 'lte',
          'carrier_name': 'Example Mobile',
        });
      });

      test('an iOS crash carries the last known values', () async {
        await Faro().reportIOSCrashesForTesting([
          iosCrash,
        ], recoveredSession: crashedSession());

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta['device'], containsPair('battery_level', 12));
        expect(meta['network'], containsPair('connection_type', 'cell'));
      });

      test('the values never reach the shared meta', () async {
        await Faro().reportAndroidCrashesForTesting([
          androidCrash,
        ], recoveredSession: crashedSession());

        expect(Faro().meta.network, isNull);
        expect(Faro().meta.device?.batteryLevel, isNull);
      });

      test('a crash without stored values sends none', () async {
        await Faro().reportAndroidCrashesForTesting([
          androidCrash,
        ], recoveredSession: crashedSession(state: null));

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta, isNot(contains('network')));
        expect(meta['device'], isNot(contains('battery_level')));
      });

      test('unreadable stored values do not block the crash', () async {
        await Faro().reportAndroidCrashesForTesting([
          androidCrash,
        ], recoveredSession: crashedSession(state: {'batteryLevel': 'full'}));

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta['device'], isNot(contains('battery_level')));
      });

      test('a group that is off now sends none of its values', () async {
        Faro().config = FaroConfig(
          appName: appName,
          appVersion: appVersion,
          appEnv: appEnv,
          apiKey: apiKey,
          collectorUrl: 'https://some-url.com',
          dynamicDeviceState: const DynamicDeviceStateConfig(network: false),
        );

        await Faro().reportAndroidCrashesForTesting([
          androidCrash,
        ], recoveredSession: crashedSession());

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta, isNot(contains('network')));
        expect(meta['device'], containsPair('battery_level', 12));
      });

      test('a crash with no matching session sends none', () async {
        await Faro().reportAndroidCrashesForTesting([androidCrash]);

        final meta = sentPayload()['meta'] as Map<String, dynamic>;
        expect(meta, isNot(contains('network')));
      });
    });

    test('native Android crash accepts the legacy stacktrace key', () async {
      const nativeTrace = 'legacy native trace';
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'stacktrace': nativeTrace,
        'timestamp': '1749080960296',
        'importance': 100,
        'processName': 'com.example.app',
      });

      await Faro().reportAndroidCrashesForTesting([crashReport]);

      final capturedException = recoveredException();
      expect(capturedException['context']['stacktrace'], nativeTrace);
    });

    test('native Android crash keeps the missing trace fallback', () async {
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'timestamp': '1749080960296',
        'importance': 100,
        'processName': 'com.example.app',
      });

      await Faro().reportAndroidCrashesForTesting([crashReport]);

      final capturedException = recoveredException();
      expect(capturedException['context']['stacktrace'], 'No stacktrace');
    });

    test('recovered crash is sent with the crashed session metadata', () async {
      Faro().transports = <BaseTransport>[mockFaroTransport];
      final currentSessionId = Faro().meta.session?.id;
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'crashed-session',
        previousSessionId: 'older-session',
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'description': 'Native crash',
        'timestamp': '1786710000000',
        'importance': 100,
        'processName': 'com.example.app',
      });

      await Faro().reportAndroidCrashesForTesting([
        crashReport,
      ], recoveredSession: recoveredSession);

      final payload =
          verify(
                () =>
                    mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
              ).captured.single
              as Map<String, dynamic>;
      expect(payload['meta']['session']['id'], 'crashed-session');
      expect(
        payload['meta']['session']['attributes'],
        containsPair('previousSession', 'older-session'),
      );
      expect(
        payload['meta']['session']['attributes'],
        containsPair('crashedSessionId', 'crashed-session'),
      );
      expect(
        payload['meta']['session']['attributes'],
        containsPair('isSampled', 'true'),
      );
      expect(payload['meta'], isNot(contains('view')));
      expect(payload['meta'], isNot(contains('user')));
      expect(payload['meta'], isNot(contains('page')));
      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      expect(
        payload['exceptions'][0]['context']['crashedSessionId'],
        'crashed-session',
      );
      expect(
        payload['exceptions'][0]['timestamp'],
        DateTime.fromMillisecondsSinceEpoch(
          1786710000000,
          isUtc: true,
        ).toIso8601String(),
      );
      expect(Faro().meta.session?.id, currentSessionId);
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test(
      'recovered iOS crash uses the original session and normal type',
      () async {
        Faro().meta.user = const FaroUser(id: 'current-user');
        Faro().meta.view = ViewMeta('current-view');
        Faro().meta.page = Page('https://example.com/current');
        final recoveredSession = PersistedSessionRecord(
          currentSessionId: 'crashed-session',
          previousSessionId: 'older-session',
          startedAt: DateTime.utc(2026, 8, 14, 12),
          lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
          isSampled: true,
        );
        final crashReport = json.encode({
          'type': 'SIGSEGV (SEGV_MAPERR)',
          'value': 'Application crash: SIGSEGV',
          'stacktrace': {
            'frames': [
              {'filename': 'Runner', 'function': 'crash', 'lineno': 42},
            ],
          },
          'timestamp': '2026-08-14T12:03:00.000Z',
          'fatal': true,
        });

        await Faro().reportIOSCrashesForTesting([
          crashReport,
        ], recoveredSession: recoveredSession);

        final payload =
            verify(
                  () => mockFaroTransport.sendHistoricalAcknowledged(
                    captureAny(),
                  ),
                ).captured.single
                as Map<String, dynamic>;
        final exception = payload['exceptions'][0] as Map<String, dynamic>;
        expect(payload['meta']['session']['id'], 'crashed-session');
        expect(
          payload['meta']['session']['attributes'],
          containsPair('isSampled', 'true'),
        );
        expect(payload['meta'], isNot(contains('user')));
        expect(payload['meta'], isNot(contains('view')));
        expect(payload['meta'], isNot(contains('page')));
        expect(exception['type'], 'crash');
        expect(exception['fatal'], isTrue);
        expect(exception['context']['nativeType'], 'SIGSEGV (SEGV_MAPERR)');
        expect(exception['context']['crashedSessionId'], 'crashed-session');
        expect(exception['stacktrace']['frames'], hasLength(1));
        verifyNever(() => mockBatchTransport.addExceptions(any()));
      },
    );

    test('recovered iOS crash reaches custom transports', () async {
      Faro().transports = <BaseTransport>[mockFaroTransport, mockBaseTransport];
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'crashed-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );
      final crashReport = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      await Faro().reportIOSCrashesForTesting([
        crashReport,
      ], recoveredSession: recoveredSession);

      verify(
        () => mockFaroTransport.sendHistoricalAcknowledged(any()),
      ).called(1);
      verify(() => mockBaseTransport.send(any())).called(1);
    });

    test(
      'recovered iOS crash continues after a custom transport throws',
      () async {
        Faro().transports = <BaseTransport>[
          mockBaseTransport,
          mockFaroTransport,
        ];
        when(
          () => mockBaseTransport.send(any()),
        ).thenThrow(StateError('transport unavailable'));
        final recoveredSession = PersistedSessionRecord(
          currentSessionId: 'crashed-session',
          previousSessionId: null,
          startedAt: DateTime.utc(2026, 8, 14, 12),
          lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
          isSampled: true,
        );
        final crashReport = json.encode({
          'type': 'SIGSEGV',
          'value': 'Application crash',
          'timestamp': '2026-08-14T12:03:00.000Z',
        });

        final accepted = await Faro().reportIOSCrashesForTesting([
          crashReport,
        ], recoveredSession: recoveredSession);

        expect(accepted, isFalse);
        verify(
          () => mockFaroTransport.sendHistoricalAcknowledged(any()),
        ).called(1);
      },
    );

    test('iOS live-session fallback preserves the structured stack', () async {
      final crashReport = json.encode({
        'type': 'SIGABRT',
        'value': 'Application crash: SIGABRT',
        'stacktrace': {
          'frames': [
            {'filename': 'Runner', 'function': 'abort'},
          ],
        },
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      await Faro().reportIOSCrashesForTesting([crashReport]);

      final payload =
          verify(
                () =>
                    mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
              ).captured.single
              as Map<String, dynamic>;
      final exception = payload['exceptions'][0] as Map<String, dynamic>;
      expect(exception['type'], 'crash');
      expect(exception['fatal'], isTrue);
      expect(exception['context']['nativeType'], 'SIGABRT');
      expect(exception['stacktrace']['frames'], hasLength(1));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test('malformed iOS crash does not block the next report', () async {
      final validCrash = json.encode({
        'type': 'SIGABRT',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      await Faro().reportIOSCrashesForTesting(['[]', validCrash]);

      verify(
        () => mockFaroTransport.sendHistoricalAcknowledged(any()),
      ).called(1);
    });

    test('iOS crash without a timestamp is ignored', () async {
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'crashed-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );
      final crashReport = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
      });

      final accepted = await Faro().reportIOSCrashesForTesting([
        crashReport,
      ], recoveredSession: recoveredSession);

      expect(accepted, isTrue);
      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test(
      'iOS keeps the native report when a live-session transport throws',
      () async {
        Faro().transports = <BaseTransport>[mockBaseTransport];
        when(
          () => mockBaseTransport.send(any()),
        ).thenThrow(StateError('transport unavailable'));
        final crashReport = json.encode({
          'type': 'SIGSEGV',
          'value': 'Application crash',
          'timestamp': '2026-08-14T12:03:00.000Z',
        });

        final accepted = await Faro().reportIOSCrashesForTesting([crashReport]);

        expect(accepted, isFalse);
      },
    );

    test('iOS keeps the native report when the collector rejects it', () async {
      when(
        () => mockFaroTransport.sendHistoricalAcknowledged(any()),
      ).thenAnswer((_) async => false);
      final crashReport = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      final accepted = await Faro().reportIOSCrashesForTesting([crashReport]);

      expect(accepted, isFalse);
    });

    test(
      'iOS keeps the native report when only offline retry is configured',
      () async {
        // ignore: deprecated_member_use_from_same_package
        Faro().transports = <BaseTransport>[OfflineTransport()];
        final crashReport = json.encode({
          'type': 'SIGSEGV',
          'value': 'Application crash',
          'timestamp': '2026-08-14T12:03:00.000Z',
        });

        final accepted = await Faro().reportIOSCrashesForTesting([crashReport]);

        expect(accepted, isFalse);
      },
    );

    test('recovered iOS crash from an unsampled session is not sent', () async {
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'unsampled-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: false,
      );
      final crashReport = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      await Faro().reportIOSCrashesForTesting([
        crashReport,
      ], recoveredSession: recoveredSession);

      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test('recovered iOS crash respects disabled data collection', () async {
      Faro().dataCollectionPolicy = mockDataCollectionPolicy;
      when(() => mockDataCollectionPolicy.isEnabled).thenReturn(false);
      final crashReport = json.encode({
        'type': 'SIGSEGV',
        'value': 'Application crash',
        'timestamp': '2026-08-14T12:03:00.000Z',
      });

      final accepted = await Faro().reportIOSCrashesForTesting([crashReport]);

      expect(accepted, isFalse);
      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test('recovered crash from an unsampled session is not sent', () async {
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'unsampled-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: false,
      );
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'timestamp': '1786710000000',
      });

      await Faro().reportAndroidCrashesForTesting([
        crashReport,
      ], recoveredSession: recoveredSession);

      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test('recovered crash respects disabled data collection', () async {
      Faro().dataCollectionPolicy = mockDataCollectionPolicy;
      when(() => mockDataCollectionPolicy.isEnabled).thenReturn(false);
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'crashed-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );

      await Faro().reportAndroidCrashesForTesting([
        json.encode({
          'reason': 'CRASH',
          'status': 0,
          'timestamp': '1786710000000',
        }),
      ], recoveredSession: recoveredSession);

      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
    });

    test('multiple recovered crashes use their matching sessions', () async {
      final firstSession = PersistedSessionRecord(
        currentSessionId: 'first-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );
      final secondSession = PersistedSessionRecord(
        currentSessionId: 'second-session',
        previousSessionId: 'first-session',
        startedAt: DateTime.utc(2026, 8, 14, 12, 10),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 15),
        isSampled: true,
      );

      await Faro().reportAndroidCrashesForTesting(
        [
          json.encode({
            'reason': 'CRASH',
            'status': 0,
            'timestamp': DateTime.utc(
              2026,
              8,
              14,
              12,
              5,
            ).millisecondsSinceEpoch,
            'processName': 'com.example.app',
          }),
          json.encode({
            'reason': 'ANR',
            'status': 0,
            'timestamp': DateTime.utc(
              2026,
              8,
              14,
              12,
              20,
            ).millisecondsSinceEpoch,
            'processName': 'com.example.app',
          }),
        ],
        recoveredSessions: <PersistedSessionRecord>[
          firstSession,
          secondSession,
        ],
        processIdentifier: 'com.example.app',
      );

      final payloads = verify(
        () => mockFaroTransport.sendHistoricalAcknowledged(captureAny()),
      ).captured;
      expect(payloads, hasLength(2));
      expect(
        payloads.map(
          (payload) =>
              (payload as Map<String, dynamic>)['meta']['session']['id'],
        ),
        <String>['first-session', 'second-session'],
      );
    });

    test('recovered crash from another process is ignored', () async {
      final recoveredSession = PersistedSessionRecord(
        currentSessionId: 'main-process-session',
        previousSessionId: null,
        startedAt: DateTime.utc(2026, 8, 14, 12),
        lastActivityAt: DateTime.utc(2026, 8, 14, 12, 5),
        isSampled: true,
      );

      await Faro().reportAndroidCrashesForTesting(
        [
          json.encode({
            'reason': 'CRASH',
            'status': 0,
            'timestamp': DateTime.utc(
              2026,
              8,
              14,
              12,
              5,
            ).millisecondsSinceEpoch,
            'processName': 'com.example.app:worker',
          }),
        ],
        recoveredSessions: <PersistedSessionRecord>[recoveredSession],
        processIdentifier: 'com.example.app',
      );

      verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
      verifyNever(() => mockBatchTransport.addExceptions(any()));
    });

    test(
      'recovered crash is ignored when persisted history is empty',
      () async {
        await Faro().reportAndroidCrashesForTesting(
          [
            json.encode({
              'reason': 'CRASH',
              'status': 0,
              'timestamp': DateTime.utc(
                2026,
                8,
                14,
                12,
                5,
              ).millisecondsSinceEpoch,
              'processName': 'com.example.app',
            }),
          ],
          recoveredSessions: const <PersistedSessionRecord>[],
          processIdentifier: 'com.example.app',
        );

        verifyNever(() => mockFaroTransport.sendHistoricalAcknowledged(any()));
        verifyNever(() => mockBatchTransport.addExceptions(any()));
      },
    );

    test('malformed recovered crash does not block later reports', () async {
      final crashReport = json.encode({
        'reason': 'CRASH',
        'status': 0,
        'timestamp': '1786710000000',
      });

      await Faro().reportAndroidCrashesForTesting(['not-json', crashReport]);

      verify(
        () => mockFaroTransport.sendHistoricalAcknowledged(any()),
      ).called(1);
    });

    test('send custom measurement', () {
      const measurementType = 'TestMeasurement';
      const measurementValue = {'key1': 1233, 'key2': 100};
      Faro().pushMeasurement(measurementValue, measurementType);
      verify(() => mockBatchTransport.addMeasurement(any())).called(1);
    });

    test(
      'enableDataCollection getter reflects DataCollectionPolicy state',
      () async {
        // Set the mock policy on Faro
        Faro().dataCollectionPolicy = mockDataCollectionPolicy;

        // Default should be enabled (as per our mock setup)
        expect(Faro().enableDataCollection, isTrue);

        // Test when policy reports disabled
        when(() => mockDataCollectionPolicy.isEnabled).thenReturn(false);
        expect(Faro().enableDataCollection, isFalse);

        // Test when policy reports enabled
        when(() => mockDataCollectionPolicy.isEnabled).thenReturn(true);
        expect(Faro().enableDataCollection, isTrue);
      },
    );

    test('enableDataCollection setter updates DataCollectionPolicy', () async {
      // Set the mock policy on Faro
      Faro().dataCollectionPolicy = mockDataCollectionPolicy;

      // Test setting to false
      Faro().enableDataCollection = false;
      verify(() => mockDataCollectionPolicy.disable()).called(1);

      // Test setting to true
      Faro().enableDataCollection = true;
      verify(() => mockDataCollectionPolicy.enable()).called(1);
    });
  });
}
