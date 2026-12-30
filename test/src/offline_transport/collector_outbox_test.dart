import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:faro/src/configurations/batch_config.dart';
import 'package:faro/src/configurations/offline_storage_config.dart';
import 'package:faro/src/data_collection_policy.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/models/models.dart';
import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/offline_transport/collector_outbox.dart';
import 'package:faro/src/offline_transport/internet_connectivity_service.dart';
import 'package:faro/src/offline_transport/outbox_lease.dart';
import 'package:faro/src/offline_transport/outbox_retry_policy.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:faro/src/transport/faro_base_transport.dart';
import 'package:faro/src/transport/faro_transport.dart';
import 'package:faro/src/util/stable_hash.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';

class MockInternetConnectivityService extends Mock
    implements InternetConnectivityService {}

class MockDataCollectionPolicy extends Mock implements DataCollectionPolicy {}

final class _ReadFailures extends IOOverrides {
  bool blocked = false;
  String? blockedPath;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.batch.json')) return file;
    final wrapped = _MockFile();
    when(() => wrapped.path).thenReturn(path);
    when(() => wrapped.uri).thenReturn(file.uri);
    when(wrapped.delete).thenAnswer((_) => file.delete());
    when(wrapped.readAsString).thenAnswer((_) {
      if (blocked && path == blockedPath) {
        throw const FileSystemException('Injected read failure');
      }
      return file.readAsString();
    });
    return wrapped;
  }
}

class _MockFile extends Mock implements File {}

/// Holds batch writes until [release], then fails them.
final class _HeldWrites extends IOOverrides {
  final Completer<void> _gate = Completer<void>();
  final Completer<void> started = Completer<void>();

  void release() => _gate.complete();

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.batch.json.tmp')) return file;
    final held = _MockFile();
    when(() => held.writeAsString(any(), flush: true)).thenAnswer((_) async {
      if (!started.isCompleted) started.complete();
      await _gate.future;
      throw FileSystemException('Injected write failure', path);
    });
    when(held.delete).thenAnswer((_) => file.delete());
    return held;
  }
}

/// The native lease of one process, without the platform channel.
class _ProcessLease {
  Object? _holder;
  Object? _last;
  int _generation = 0;

  int? claim(Object engine) {
    if (_last != engine) {
      _last = engine;
      _generation++;
    }
    _holder ??= engine;
    return _holder == engine ? _generation : null;
  }

  void release(Object engine) {
    if (_holder == engine) _holder = null;
  }

  void destroy(Object engine) {
    release(engine);
    _generation++;
    if (_last == engine) _last = null;
  }
}

class _EngineLease implements OutboxLease {
  _EngineLease(this.process);

  final _ProcessLease process;

  @override
  Future<int?> claim() async => process.claim(this);

  @override
  Future<void> release() async => process.release(this);
}

class _DeniedLease implements OutboxLease {
  @override
  Future<int?> claim() async => null;

  @override
  Future<void> release() async {}
}

/// The outbox folder of a process without a known identifier.
String _outboxPath(String base) => '$base/faro-outbox/${stableHash('')}';

/// The destination key of the test collector.
final _testDestination = stableHash(
  'https://collector.example/collect\ntest-key',
);

class _RecordingTransport extends BaseTransport {
  final List<Map<String, dynamic>> payloads = [];

  @override
  Future<void> send(Map<String, dynamic> payloadJson) async {
    payloads.add(payloadJson);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory directory;
  late MockInternetConnectivityService connectivity;
  late StreamController<bool> changes;
  late List<CollectorOutbox> outboxes;
  late List<http.Request> requests;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('faro_outbox_transport_');
    changes = StreamController<bool>.broadcast();
    connectivity = MockInternetConnectivityService();
    when(() => connectivity.isOnline).thenReturn(true);
    when(
      () => connectivity.onConnectivityChanged,
    ).thenAnswer((_) => changes.stream);
    outboxes = [];
    requests = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => directory.path);
  });

  tearDown(() async {
    for (final outbox in outboxes) {
      await outbox.dispose();
    }
    Faro().transports = [];
    Faro().dataCollectionPolicy = null;
    await changes.close();
    await Faro.resetForTesting();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  FaroTransport collector(
    Future<http.Response> Function(http.Request) respond, {
    int? maxBufferLimit,
  }) {
    final client = MockClient((request) async {
      requests.add(request);
      return respond(request);
    });
    addTearDown(client.close);
    return FaroTransport(
      collectorUrl: 'https://collector.example/collect',
      apiKey: 'test-key',
      sessionIdResolver: () => 'live-session',
      maxBufferLimit: maxBufferLimit,
      httpClient: client,
    );
  }

  FaroTransport accepting() => collector((_) async => http.Response('', 202));

  CollectorOutbox outbox({
    FaroTransport? destination,
    OfflineStorageConfig config = const OfflineStorageConfig(enabled: true),
    bool acceptsNewBatches = true,
    OutboxLease lease = const UnsharedOutboxLease(),
    Duration initialRetryDelay = const Duration(seconds: 10),
    Duration maxRetryDelay = const Duration(seconds: 10),
    Duration requestTimeout = const Duration(seconds: 30),
  }) {
    final transport = CollectorOutbox(
      collector: destination ?? accepting(),
      config: config,
      acceptsNewBatches: acceptsNewBatches,
      lease: lease,
      internetConnectivityService: connectivity,
      initialRetryDelay: initialRetryDelay,
      maxRetryDelay: maxRetryDelay,
      requestTimeout: requestTimeout,
    );
    outboxes.add(transport);
    return transport;
  }

  Map<String, dynamic> payload({String session = 'original-session'}) => {
    'meta': {
      'session': {'id': session},
    },
    'events': [
      {'name': 'test_event', 'timestamp': '2026-11-12T00:00:00Z'},
    ],
  };

  /// Saves a batch without starting delivery, like an earlier launch did.
  Future<void> saveEarlier(
    CollectorOutbox transport,
    Map<String, dynamic> batch,
  ) async {
    final store = await transport.storeForTesting;
    expect(await store.enqueue(jsonEncode(batch)), isNotNull);
  }

  Future<void> waitUntil(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(condition(), isTrue);
  }

  group('CollectorOutbox:', () {
    test('lost acknowledgement retries the original frame window', () async {
      final destination = collector((_) async {
        if (requests.length == 1) {
          throw const SocketException('lost acknowledgement');
        }
        return http.Response('', 202);
      });
      final queue = outbox(
        destination: destination,
        initialRetryDelay: const Duration(milliseconds: 30),
        maxRetryDelay: const Duration(milliseconds: 30),
      );
      final batch = BatchTransport(
        payload: Payload(Meta(view: ViewMeta('New screen'))),
        transports: [destination],
        batchConfig: BatchConfig(enabled: false),
      );
      addTearDown(batch.dispose);
      final probe = VisitProbe(
        sessionId: 'original',
        platform: 'android',
        nextId: () => 'window',
      );
      void deliver(int id, int start, int span) {
        probe.post(start, id);
        final reports = probe.timings(start + span + 1, [
          (
            id: id,
            startUs: start,
            buildUs: start,
            builtUs: start,
            rasterUs: start,
            endUs: start + span,
            spanUs: span,
          ),
        ]);
        for (final report in reports) {
          unawaited(batch.flush(report.payload, capture: report.device));
        }
      }

      deliver(1, 10, 100);
      probe.start(120, 'Details');
      deliver(2, 130, 43000);
      probe.cut(44000, DateTime.utc(2026));
      deliver(3, 45000, 100);
      await waitUntil(() => requests.length >= 2);
      await queue.replayCachedData();
      expect(requests, hasLength(2));
      expect(requests.last.bodyBytes, requests.first.bodyBytes);
      final report = Payload.fromJson(jsonDecode(requests.last.body));
      expect(report.meta!.session!.id, 'original');
      expect(report.meta!.view!.name, 'Details');
      expect(report.events.map((e) => e.name), [
        'app.jank',
        'faro.jank.coverage',
      ]);
      expect(report.events.map((e) => e.attributes!['faro.jank.window_id']), [
        'window',
        'window',
      ]);
      expect((await queue.storeForTesting).pending(), completion(isEmpty));
    });

    test('an unreadable oldest file does not stall later delivery', () async {
      final faults = _ReadFailures();
      await IOOverrides.runWithIOOverrides(() async {
        final transport = outbox();
        await saveEarlier(transport, payload(session: 'unreadable'));
        await Future<void>.delayed(const Duration(milliseconds: 2));
        await saveEarlier(transport, payload(session: 'readable'));
        final store = await transport.storeForTesting;
        faults.blockedPath = (await store.pending()).first.file.path;
        faults.blocked = true;
        await transport.replayCachedData();
        expect(requests, hasLength(1));
        expect(jsonDecode(requests.single.body), payload(session: 'readable'));
        expect(await store.pending(), hasLength(1));
        faults.blocked = false;
        await transport.replayCachedData();
        expect(requests, hasLength(2));
        expect(await store.pending(), isEmpty);
      }, faults);
    });

    test(
      'new batches persist while an older HTTP request is pending',
      () async {
        final held = Completer<http.Response>();
        var attempts = 0;
        final transport = outbox(
          destination: collector((_) {
            attempts++;
            return attempts == 1
                ? held.future
                : Future.value(http.Response('', 202));
          }),
        );
        try {
          await transport.send(payload(session: 'first'));
          await waitUntil(() => requests.isNotEmpty);
          await transport
              .send(payload(session: 'second'))
              .timeout(const Duration(seconds: 2));
          expect(
            await (await transport.storeForTesting).pending(),
            hasLength(2),
          );
        } finally {
          held.complete(http.Response('', 202));
        }
        await transport.replayCachedData();
        expect(requests, hasLength(2));
      },
    );

    test('opt-out during delivery cannot resurrect an old batch', () async {
      final held = Completer<http.Response>();
      var attempts = 0;
      final transport = outbox(
        destination: collector((_) {
          attempts++;
          return attempts == 1
              ? held.future
              : Future.value(http.Response('', 202));
        }),
      );
      try {
        await transport.send(payload(session: 'discard-me'));
        await waitUntil(() => requests.isNotEmpty);
        final policy = MockDataCollectionPolicy();
        var enabled = false;
        when(() => policy.isEnabled).thenAnswer((_) => enabled);
        Faro().dataCollectionPolicy = policy;
        await transport.discardCachedData();
        enabled = true;
        await transport.send(payload(session: 'keep-me'));
      } finally {
        held.complete(http.Response('', 503));
      }
      await transport.replayCachedData();
      expect(requests, hasLength(2));
      expect(jsonDecode(requests.last.body), payload(session: 'keep-me'));
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('persists online payload before collector delivery', () async {
      final response = Completer<http.Response>();
      final transport = outbox(destination: collector((_) => response.future));
      try {
        expect(await transport.send(payload()), OutboxHandoff.saved);
        final store = await transport.storeForTesting;
        await waitUntil(() => requests.isNotEmpty);
        expect(await store.pending(), hasLength(1));
        response.complete(http.Response('unavailable', 503));
        await transport.replayCachedData();
        expect(await store.pending(), hasLength(1));
      } finally {
        if (!response.isCompleted) response.complete(http.Response('', 503));
      }
    });

    test('snapshots nested payloads before awaiting storage', () async {
      final held = Completer<http.Response>();
      final transport = outbox(destination: collector((_) => held.future));
      try {
        final original = payload();
        final handoff = transport.send(original);
        (original['meta'] as Map<String, dynamic>)['session'] = {
          'id': 'changed',
        };
        await handoff;
        final store = await transport.storeForTesting;
        final entries = await store.pending();
        expect(await entries.single.readPayload(), payload());
      } finally {
        held.complete(http.Response('', 503));
      }
    });

    test('connectivity is only a hint and cannot prevent delivery', () async {
      when(() => connectivity.isOnline).thenReturn(false);
      final transport = outbox();
      await transport.send(payload());
      await transport.replayCachedData();
      expect(requests, hasLength(1));
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    for (final status in [200, 202, 204, 400, 401, 403, 413, 422]) {
      test('removes terminal HTTP $status', () async {
        final transport = outbox(
          destination: collector((_) async => http.Response('', status)),
        );
        await transport.send(payload());
        await transport.replayCachedData();
        expect(requests, hasLength(1));
        expect(await (await transport.storeForTesting).pending(), isEmpty);
      });
    }

    for (final status in [408, 429, 500, 503]) {
      test(
        'retains retryable HTTP $status without overlapping replays',
        () async {
          final transport = outbox(
            destination: collector((_) async => http.Response('', status)),
          );
          await transport.send(payload());
          await Future.wait(
            List.generate(5, (_) => transport.replayCachedData()),
          );
          expect(requests, hasLength(1));
          expect(
            await (await transport.storeForTesting).pending(),
            hasLength(1),
          );
        },
      );
    }

    test('retains network failures', () async {
      final transport = outbox(
        destination: collector((_) async {
          throw http.ClientException('unavailable');
        }),
      );
      await transport.send(payload());
      await transport.replayCachedData();
      expect(await (await transport.storeForTesting).pending(), hasLength(1));
    });

    test('retains payloads rejected by a full task buffer', () async {
      final transport = outbox(
        destination: collector(
          (_) async => http.Response('', 202),
          maxBufferLimit: 0,
        ),
      );
      await transport.send(payload());
      await transport.replayCachedData();
      expect(requests, isEmpty);
      expect(await (await transport.storeForTesting).pending(), hasLength(1));
    });

    test('timer retries without any connectivity transition', () async {
      final delivered = Completer<void>();
      var attempts = 0;
      final transport = outbox(
        initialRetryDelay: const Duration(milliseconds: 30),
        maxRetryDelay: const Duration(milliseconds: 30),
        destination: collector((_) async {
          attempts++;
          if (attempts == 1) return http.Response('', 503);
          if (!delivered.isCompleted) delivered.complete();
          return http.Response('', 202);
        }),
      );
      await transport.send(payload());
      await delivered.future.timeout(const Duration(seconds: 5));
      await transport.replayCachedData();
      expect(attempts, 2);
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('new batches and reconnects respect persisted Retry-After', () async {
      final destination = collector(
        (_) async => http.Response('', 429, headers: {'Retry-After': '120'}),
      );
      final first = outbox(destination: destination);
      await first.send(payload());
      await first.replayCachedData();
      await first.dispose();
      final restarted = outbox(destination: destination);
      await restarted.send(payload());
      changes.add(true);
      await restarted.replayCachedData();
      expect(requests, hasLength(1));
      expect(await (await restarted.storeForTesting).pending(), hasLength(2));
      final retry = await (await restarted.storeForTesting).readRetryState();
      expect(
        retry.retryAt?.isAfter(
          DateTime.now().add(const Duration(seconds: 110)),
        ),
        isTrue,
      );
    });

    test(
      'stores in Application Support and migrates the Documents cache',
      () async {
        final support = await Directory('${directory.path}/support').create();
        final documents = await Directory(
          '${directory.path}/documents',
        ).create();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(
              channel,
              (call) async => switch (call.method) {
                'getApplicationSupportDirectory' => support.path,
                'getApplicationDocumentsDirectory' => documents.path,
                _ => null,
              },
            );
        await File('${documents.path}/rum_log.json').writeAsString(
          jsonEncode({
            'timestamp': DateTime.now().millisecondsSinceEpoch,
            'payload': payload(session: 'legacy-session'),
          }),
        );
        final held = Completer<http.Response>();
        final transport = outbox(destination: collector((_) => held.future));
        try {
          await transport.send(payload());
          final store = await transport.storeForTesting;
          expect(store.directory.path, _outboxPath(support.path));
          await waitUntil(() => requests.isNotEmpty);
          expect(await store.pending(), hasLength(2));
          expect(File('${documents.path}/rum_log.json').existsSync(), isFalse);
          expect(
            Directory('${documents.path}/faro-outbox').existsSync(),
            isFalse,
          );
        } finally {
          held.complete(http.Response('', 503));
        }
      },
    );

    test('caps a huge Retry-After before saving the deadline', () async {
      final transport = outbox(
        destination: collector(
          (_) async =>
              http.Response('', 503, headers: {'Retry-After': '99999999'}),
        ),
      );
      await transport.send(payload());
      await transport.replayCachedData();
      final retry = await (await transport.storeForTesting).readRetryState();
      final latest = DateTime.now().add(OutboxRetryPolicy.maxServerDelay);
      expect(retry.retryAt, isNotNull);
      expect(retry.retryAt!.isAfter(latest), isFalse);
      expect(
        retry.retryAt!.isAfter(DateTime.now().add(const Duration(minutes: 59))),
        isTrue,
      );
    });

    test('caps and rewrites a far-future deadline loaded from disk', () async {
      final retryFile = File('${_outboxPath(directory.path)}/retry.json');
      await retryFile.parent.create(recursive: true);
      await retryFile.writeAsString(
        jsonEncode({
          'destination': _testDestination,
          'retryAt': DateTime.now()
              .add(const Duration(days: 1000))
              .millisecondsSinceEpoch,
          'failures': 3,
        }),
      );
      final transport = outbox();
      await transport.send(payload());
      await transport.replayCachedData();
      expect(requests, isEmpty);
      final retry = await (await transport.storeForTesting).readRetryState();
      final latest = DateTime.now().add(OutboxRetryPolicy.maxServerDelay);
      expect(retry.retryAt, isNotNull);
      expect(retry.retryAt!.isAfter(latest), isFalse);
      expect(retry.failures, 3);
    });

    test('startup sends the saved copy after interrupted delivery', () async {
      final held = Completer<http.Response>();
      final first = outbox(destination: collector((_) => held.future));
      await first.send(payload());
      await waitUntil(() => requests.isNotEmpty);
      final stopping = first.dispose();
      held.complete(http.Response('', 503));
      await stopping;
      final restarted = outbox();
      await restarted.replayCachedData();
      expect(requests, hasLength(2));
      expect(jsonDecode(requests.last.body), payload());
      expect(await (await restarted.storeForTesting).pending(), isEmpty);
    });

    test(
      'bounded request timeout releases delivery for later retries',
      () async {
        final held = Completer<http.Response>();
        final transport = outbox(
          destination: collector((_) => held.future),
          requestTimeout: const Duration(milliseconds: 20),
        );
        await transport.send(payload());
        await transport.replayCachedData();
        expect(await (await transport.storeForTesting).pending(), hasLength(1));
        held.complete(http.Response('', 202));
      },
    );

    test('historical replay does not invalidate the current session', () async {
      final invalidated = <String>[];
      final destination = collector(
        (_) async => http.Response(
          '',
          202,
          headers: {'x-faro-session-status': 'invalid'},
        ),
      );
      destination.sessionInvalidatedHandler = invalidated.add;
      final transport = outbox(destination: destination);
      Faro().meta.session = Session('new-session');
      await transport.send(payload(session: 'old-session'));
      await transport.replayCachedData();
      expect(invalidated, isEmpty);
      expect(jsonDecode(requests.single.body), payload(session: 'old-session'));
    });

    test(
      'a fresh live batch still processes receiver session invalidation',
      () async {
        final invalidated = <String>[];
        final destination = collector(
          (_) async => http.Response(
            '',
            202,
            headers: {'x-faro-session-status': 'invalid'},
          ),
        );
        destination.sessionInvalidatedHandler = invalidated.add;
        final transport = outbox(destination: destination);
        Faro().meta.session = Session('live-session');
        await transport.send(payload(session: 'live-session'));
        await transport.replayCachedData();
        expect(invalidated, ['live-session']);
      },
    );

    test('disabled collection neither delivers nor removes batches', () async {
      final transport = outbox();
      await saveEarlier(transport, payload());
      final policy = MockDataCollectionPolicy();
      when(() => policy.isEnabled).thenReturn(false);
      Faro().dataCollectionPolicy = policy;
      await transport.replayCachedData();
      expect(requests, isEmpty);
      expect(await (await transport.storeForTesting).pending(), hasLength(1));

      // An opt-out removes them.
      await transport.discardCachedData();
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('the next drain finishes an opt-out that failed', () async {
      await saveEarlier(outbox(), payload());
      final policy = MockDataCollectionPolicy();
      when(() => policy.isEnabled).thenReturn(false);
      Faro().dataCollectionPolicy = policy;

      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        channel,
        (_) async => throw PlatformException(code: 'unavailable'),
      );
      final transport = outbox();
      await transport.discardCachedData();

      messenger.setMockMethodCallHandler(channel, (_) async => directory.path);
      await transport.replayCachedData();
      expect(requests, isEmpty);
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('a disabled collection discards a new batch on purpose', () async {
      final policy = MockDataCollectionPolicy();
      when(() => policy.isEnabled).thenReturn(false);
      Faro().dataCollectionPolicy = policy;
      final transport = outbox();
      expect(await transport.send(payload()), OutboxHandoff.discarded);
    });

    test('serialization failure is reported as not saved', () async {
      final transport = outbox();
      expect(
        await transport.send({'invalid': DateTime.now()}),
        OutboxHandoff.notSaved,
      );
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('dispose detaches the outbox from its collector', () async {
      final destination = accepting();
      final transport = outbox(destination: destination);
      expect(collectorOutboxOf(destination), same(transport));
      await transport.dispose();
      expect(collectorOutboxOf(destination), isNull);
    });
  });

  group('FaroTransport with an outbox:', () {
    test('saves a batch and delivers it through the outbox', () async {
      final destination = accepting();
      final transport = outbox(destination: destination);
      await destination.send(payload());
      await transport.replayCachedData();
      expect(requests, hasLength(1));
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('a failed save gets one direct attempt', () async {
      // The outbox folder cannot be created below a regular file.
      final blocker = await File('${directory.path}/blocker').create();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async => blocker.path);
      final destination = accepting();
      final transport = outbox(destination: destination);
      expect(await transport.send(payload()), OutboxHandoff.notSaved);
      expect(requests, isEmpty);
      await destination.send(payload());
      expect(requests, hasLength(1));
      expect(jsonDecode(requests.single.body), payload());
    });

    test('an oversized batch gets one direct attempt', () async {
      final destination = accepting();
      final transport = outbox(
        destination: destination,
        config: const OfflineStorageConfig(enabled: true, maxBytes: 64),
      );
      await destination.send(payload());
      expect(requests, hasLength(1));
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('a save that fails after an opt-out is not sent directly', () async {
      final destination = accepting();
      final transport = outbox(destination: destination);
      // Index the store first, so the held write is the batch itself.
      await transport.storeForTesting.then((store) => store.pending());
      final writes = _HeldWrites();
      await IOOverrides.runWithIOOverrides(() async {
        final sending = destination.send(payload(session: 'before-opt-out'));
        await writes.started.future;
        // Collection is turned off and on again while the write is pending.
        // The purge waits for the write, so it is awaited after the release.
        final purge = transport.discardCachedData();
        writes.release();
        await sending;
        await purge;
      }, writes);
      expect(requests, isEmpty);
    });

    test('drops batches saved for another collector', () async {
      final earlier = outbox(
        destination: FaroTransport(
          collectorUrl: 'https://other.example/collect',
          apiKey: 'other-key',
          sessionIdResolver: () => 'live-session',
          httpClient: MockClient((_) async => http.Response('', 503)),
        ),
      );
      await saveEarlier(earlier, payload(session: 'other-tenant'));
      await earlier.dispose();
      final transport = outbox();
      await transport.replayCachedData();
      expect(requests, isEmpty);
      expect(await (await transport.storeForTesting).pending(), isEmpty);
    });

    test('drops batches saved with another x-api-key header', () async {
      final earlier = outbox(
        destination: FaroTransport(
          collectorUrl: 'https://collector.example/collect',
          apiKey: 'test-key',
          headers: const {'X-API-Key': 'other-tenant-key'},
          sessionIdResolver: () => 'live-session',
          httpClient: MockClient((_) async => http.Response('', 503)),
        ),
      );
      await saveEarlier(earlier, payload(session: 'other-tenant'));
      await earlier.dispose();
      final transport = outbox();
      await transport.replayCachedData();
      expect(requests, isEmpty);
    });

    test('a failed save is not sent while the collector throttles', () async {
      final destination = collector(
        (_) async => http.Response('', 503, headers: {'Retry-After': '120'}),
      );
      final transport = outbox(
        destination: destination,
        config: const OfflineStorageConfig(enabled: true, maxBytes: 400),
      );
      await destination.send(payload());
      await transport.replayCachedData();
      expect(transport.isThrottled, isTrue);
      final oversized = payload()..['logs'] = [List.filled(100, 'x').join()];
      await destination.send(oversized);
      expect(requests, hasLength(1));
    });

    test('a discarded batch is not sent directly', () async {
      final policy = MockDataCollectionPolicy();
      when(() => policy.isEnabled).thenReturn(false);
      Faro().dataCollectionPolicy = policy;
      final destination = accepting();
      outbox(destination: destination);
      await destination.send(payload());
      expect(requests, isEmpty);
    });

    test('batching sends the primary collector through the outbox', () async {
      final primary = accepting();
      var secondaryRequests = 0;
      final secondary = collector((_) async {
        secondaryRequests++;
        return http.Response('', 202);
      });
      final transport = outbox(destination: primary);
      final custom = _RecordingTransport();
      final batch = BatchTransport(
        payload: Payload(Meta()),
        batchConfig: BatchConfig(enabled: false),
        transports: [primary, custom, secondary],
      );
      final data = Payload(Meta())..events.add(Event('test'));
      await batch.flush(data);
      await transport.replayCachedData();
      // One request through the outbox and one live for the secondary.
      expect(requests, hasLength(2));
      expect(secondaryRequests, 1);
      expect(custom.payloads, hasLength(1));
      expect(await (await transport.storeForTesting).pending(), isEmpty);
      await transport.replayCachedData();
      expect(requests, hasLength(2));
      batch.dispose();
    });
  });

  group('CollectorOutbox drain-only:', () {
    CollectorOutbox drainOnly({FaroTransport? destination}) => outbox(
      destination: destination,
      config: const OfflineStorageConfig(),
      acceptsNewBatches: false,
    );

    test('creates no files when nothing was saved earlier', () async {
      final transport = drainOnly();
      await transport.replayCachedData();
      await transport.discardCachedData();
      expect(Directory('${directory.path}/faro-outbox').existsSync(), isFalse);
      expect(requests, isEmpty);
    });

    test('delivers an earlier backlog once', () async {
      final earlier = outbox(
        destination: collector((_) async => http.Response('', 503)),
      );
      await saveEarlier(earlier, payload(session: 'earlier'));
      await earlier.dispose();
      final transport = drainOnly();
      await transport.replayCachedData();
      expect(requests, hasLength(1));
      expect(jsonDecode(requests.single.body), payload(session: 'earlier'));
      final later = drainOnly();
      await later.replayCachedData();
      expect(requests, hasLength(1));
      expect(await (await later.storeForTesting).pending(), isEmpty);
    });

    test('leaves a rum_log.json alone, since the app did not opt in', () async {
      final legacy = File('${directory.path}/rum_log.json');
      await legacy.writeAsString(
        jsonEncode({
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'payload': payload(session: 'legacy'),
        }),
      );
      final transport = drainOnly();
      await transport.replayCachedData();
      await transport.discardCachedData();
      expect(requests, isEmpty);
      expect(legacy.existsSync(), isTrue);
    });

    test('does not save new batches or attach to the collector', () async {
      final destination = accepting();
      final transport = drainOnly(destination: destination);
      expect(collectorOutboxOf(destination), isNull);
      expect(await transport.send(payload()), OutboxHandoff.notSaved);
      await destination.send(payload());
      expect(requests, hasLength(1));
      expect(Directory('${directory.path}/faro-outbox').existsSync(), isFalse);
    });
  });

  group('several engines in one process:', () {
    late _ProcessLease process;

    setUp(() => process = _ProcessLease());

    List<Object?> sentSessions() => [
      for (final request in requests)
        ((jsonDecode(request.body) as Map)['meta'] as Map)['session']['id'],
    ];

    test(
      'an engine with storage off cannot stop another from saving',
      () async {
        final down = collector(
          (_) async => throw const SocketException('down'),
        );
        final push = outbox(
          destination: down,
          acceptsNewBatches: false,
          lease: _EngineLease(process),
        );
        await push.replayCachedData();

        final ui = outbox(destination: down, lease: _EngineLease(process));
        expect(await ui.send(payload(session: 'ui')), OutboxHandoff.saved);
        await ui.replayCachedData();
        expect(await (await ui.storeForTesting).pending(), hasLength(1));

        // It may also start while the other one is saving.
        final later = outbox(
          destination: down,
          acceptsNewBatches: false,
          lease: _EngineLease(process),
        );
        await later.replayCachedData();
        expect(await ui.send(payload(session: 'ui-2')), OutboxHandoff.saved);
        final onDisk = await outbox(destination: down).storeForTesting;
        expect(await onDisk.pending(), hasLength(2));
      },
    );

    test('batches saved during another delivery are sent once', () async {
      final held = Completer<http.Response>();
      final destination = collector(
        (_) => requests.length == 1
            ? held.future
            : Future.value(http.Response('', 202)),
      );
      final push = outbox(
        destination: destination,
        lease: _EngineLease(process),
      );
      final ui = outbox(destination: destination, lease: _EngineLease(process));

      await push.send(payload(session: 'push'));
      await waitUntil(() => requests.length == 1);
      expect(await ui.send(payload(session: 'ui')), OutboxHandoff.saved);
      await ui.replayCachedData();
      expect(requests, hasLength(1));

      // The pass that is already running also sends what the other engine
      // saved. Disposing that engine keeps its retry timer out of the way.
      await ui.dispose();
      held.complete(http.Response('', 202));
      await waitUntil(() => requests.length == 2);
      expect(sentSessions(), ['push', 'ui']);
      await push.replayCachedData();
      expect(requests, hasLength(2));
    });

    test('an engine takes over after another is destroyed', () async {
      final held = Completer<http.Response>();
      addTearDown(() => held.complete(http.Response('', 503)));
      final pushLease = _EngineLease(process);
      final push = outbox(
        destination: collector((_) => held.future),
        lease: pushLease,
      );
      await push.send(payload(session: 'push'));
      await waitUntil(() => requests.length == 1);

      final ui = outbox(lease: _EngineLease(process));
      await ui.replayCachedData();
      expect(requests, hasLength(1));

      process.destroy(pushLease);
      await ui.replayCachedData();
      expect(sentSessions(), ['push', 'push']);
      expect(await (await ui.storeForTesting).pending(), isEmpty);
    });

    test('a batch of an engine that never claimed is delivered', () async {
      final ui = outbox(lease: _EngineLease(process));
      await ui.replayCachedData();

      // Destroyed after its first save, before it could ask for the lease.
      final pushLease = _EngineLease(process);
      await saveEarlier(outbox(lease: pushLease), payload(session: 'push'));
      process.destroy(pushLease);

      await ui.replayCachedData();
      expect(sentSessions(), ['push']);
    });

    test('a retry deadline applies to every engine', () async {
      final throttled = collector(
        (_) async => http.Response('', 429, headers: {'retry-after': '60'}),
      );
      final push = outbox(destination: throttled, lease: _EngineLease(process));
      final ui = outbox(destination: throttled, lease: _EngineLease(process));
      await ui.replayCachedData();
      await push.send(payload(session: 'push'));
      await push.replayCachedData();
      expect(requests, hasLength(1));

      await ui.send(payload(session: 'ui'));
      await ui.replayCachedData();
      expect(requests, hasLength(1));
    });

    test('an opt-out removes what another engine saved', () async {
      final down = collector((_) async => throw const SocketException('down'));
      final push = outbox(destination: down, lease: _EngineLease(process));
      final ui = outbox(destination: down, lease: _EngineLease(process));
      await push.send(payload(session: 'push'));
      await push.replayCachedData();
      await ui.discardCachedData();
      expect(await (await outbox().storeForTesting).pending(), isEmpty);
    });

    test('an engine that missed an opt-in keeps what another saved', () async {
      final down = collector((_) async => throw const SocketException('down'));
      for (final storageOn in [true, false]) {
        final ui = outbox(destination: down, lease: _EngineLease(process));
        await ui.send(payload(session: 'ui'));
        await ui.replayCachedData();
        final saved = (await (await ui.storeForTesting).pending()).length;

        // Each engine has its own setting; this one was off when it started.
        final policy = MockDataCollectionPolicy();
        when(() => policy.isEnabled).thenReturn(false);
        Faro().dataCollectionPolicy = policy;
        final push = outbox(
          destination: down,
          acceptsNewBatches: storageOn,
          lease: _EngineLease(process),
        );
        await push.replayCachedData();
        Faro().dataCollectionPolicy = null;

        final onDisk = await outbox(destination: down).storeForTesting;
        expect(await onDisk.pending(), hasLength(saved));
      }
    });

    test('two delivering engines do not repeat a batch', () async {
      final slow = collector((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        return http.Response('', 202);
      });
      final engines = [
        for (var i = 0; i < 2; i++)
          outbox(destination: slow, lease: _EngineLease(process)),
      ];
      await Future.wait([
        for (var i = 0; i < 20; i++)
          engines[i % 2].send(payload(session: 'batch-$i')),
      ]);
      await waitUntil(() => requests.length >= 20);
      for (final engine in engines) {
        await engine.replayCachedData();
      }
      expect(sentSessions(), hasLength(20));
      expect(sentSessions().toSet(), hasLength(20));
    });

    test('an engine with storage off does not apply its own limits', () async {
      final down = collector((_) async => throw const SocketException('down'));
      final ui = outbox(destination: down, lease: _EngineLease(process));
      for (var i = 0; i < 3; i++) {
        await ui.send(payload(session: 'ui-$i'));
      }
      await ui.replayCachedData();
      final push = outbox(
        destination: down,
        config: const OfflineStorageConfig(maxCount: 1),
        acceptsNewBatches: false,
        lease: _EngineLease(process),
      );
      await push.replayCachedData();
      expect(await (await outbox().storeForTesting).pending(), hasLength(3));
    });

    test('a push engine with storage off that starts first keeps the backlog '
        'within the limits of the UI', () async {
      final down = collector((_) async => throw const SocketException('down'));
      final ui = outbox(
        destination: down,
        config: const OfflineStorageConfig(maxAge: Duration(days: 7)),
      );
      for (var i = 0; i < 3; i++) {
        await ui.send(payload(session: 'ui-$i'));
      }
      await ui.dispose();

      // A new process, which the push message starts.
      final push = outbox(
        destination: down,
        config: const OfflineStorageConfig(
          maxAge: Duration(microseconds: 1),
          maxCount: 1,
          maxBytes: 1,
        ),
        acceptsNewBatches: false,
        lease: _EngineLease(process),
      );
      await push.replayCachedData();
      expect(await (await outbox().storeForTesting).pending(), hasLength(3));
    });

    test('an engine with storage off keeps the retry deadline', () async {
      final busy = collector(
        (_) async => http.Response('', 429, headers: {'retry-after': '3600'}),
      );
      final first = outbox(destination: busy);
      await first.send(payload(session: 'ui'));
      await first.replayCachedData();
      expect(requests, hasLength(1));
      final batch = (await (await first.storeForTesting).pending()).single.file;
      await first.dispose();
      // Expire the batch on disk. A short maxAge can expire it before the
      // first request when the machine is slow.
      final record =
          jsonDecode(await batch.readAsString()) as Map<String, dynamic>;
      await batch.writeAsString(jsonEncode({...record, 'expires': 0}));

      final push = outbox(
        destination: busy,
        acceptsNewBatches: false,
        lease: _EngineLease(process),
      );
      await push.replayCachedData();
      expect(batch.existsSync(), isFalse);
      final ui = outbox(destination: busy, lease: _EngineLease(process));
      expect(await ui.send(payload(session: 'ui-2')), OutboxHandoff.saved);
      await ui.replayCachedData();
      expect(requests, hasLength(1));
    });

    test('a batch that cannot be saved waits for the deadline of another '
        'engine', () async {
      final busy = collector(
        (_) async => http.Response('', 429, headers: {'retry-after': '3600'}),
      );
      final ui = outbox(
        destination: busy,
        config: const OfflineStorageConfig(maxBytes: 1),
        lease: _EngineLease(process),
      );
      await ui.replayCachedData();
      final push = outbox(
        destination: collector(
          (_) async => http.Response('', 429, headers: {'retry-after': '3600'}),
        ),
        lease: _EngineLease(process),
      );
      await push.send(payload(session: 'push'));
      await push.replayCachedData();

      expect(await ui.send(payload(session: 'ui')), OutboxHandoff.notSaved);
      expect(ui.isThrottled, isTrue);
    });

    test('batches stay saved when the lease is unavailable', () async {
      final transport = outbox(lease: _DeniedLease());
      expect(await transport.send(payload()), OutboxHandoff.saved);
      await transport.replayCachedData();
      expect(requests, isEmpty);
      expect(await (await transport.storeForTesting).pending(), hasLength(1));
    });
  });
}
