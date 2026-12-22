import 'dart:async';

import 'package:faro/faro.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _channel = MethodChannel('faro_example/offline_storage_harness');

/// Runs in each engine of `OfflineStorageEnginesTest`.
///
/// [args] are the event name to send, the collector URL, and `on` or `off` for
/// offline storage.
Future<void> runOfflineStorageEngineHarness(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final [event, collectorUrl, storage] = args;
  try {
    await Faro().init(
      optionsConfiguration: FaroConfig(
        appName: 'offline-storage-harness',
        appVersion: '1.0.0',
        appEnv: 'test',
        apiKey: 'test-api-key',
        collectorUrl: collectorUrl,
        offlineStorage: OfflineStorageConfig(enabled: storage == 'on'),
        batchConfig: BatchConfig(enabled: false),
        enableFlutterErrorReporting: false,
        enableCrashReporting: false,
        memoryUsageVitals: false,
        cpuUsageVitals: false,
        anrTracking: false,
        enableUiActivityMonitoring: false,
        persistUser: false,
      ),
    );
    Faro().enableDataCollection = true;
    Faro().pushEvent(event);
    await _channel.invokeMethod<void>('started');
  } catch (error, stackTrace) {
    await _channel.invokeMethod<void>('failed', '$error\n$stackTrace');
  }
}
