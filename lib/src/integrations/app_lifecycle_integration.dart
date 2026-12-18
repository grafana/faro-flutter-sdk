import 'dart:async';
import 'dart:developer';

import 'package:dartypod/dartypod.dart';
import 'package:faro/src/core/pod.dart';
import 'package:faro/src/models/event.dart';
import 'package:faro/src/native_platform_interaction/faro_native_methods.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/session/session_manager.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:faro/src/user_actions/telemetry_router.dart';
import 'package:faro/src/user_actions/user_action_types.dart';
import 'package:flutter/services.dart';

/// The platform whose app lifecycle is reported.
enum AppLifecyclePlatform {
  /// iOS and iPadOS, reported as `ios.app.state`.
  ios('ios.app.state'),

  /// Android, reported as `android.app.state`.
  android('android.app.state');

  const AppLifecyclePlatform(this.stateAttribute);

  /// The OpenTelemetry attribute that carries the state.
  final String stateAttribute;
}

/// Emits the OpenTelemetry `device.app.lifecycle` event from the lifecycle
/// the plugin observes in native code.
///
/// The native side sends the state the app was in when it started observing,
/// when it can tell it, then each change, each with the time it observed it.
/// Without a starting state, as for an `inactive` start on iOS, the first
/// change is the first event. It delivers each state once per process, so an
/// engine that starts later in the same process, or a hot restart, only gets
/// the changes after it started listening.
///
/// On iOS the states follow the five `UIApplication` notifications. On Android
/// they follow process visibility: `created`, `foreground` and `background`.
/// Flutter's
/// `AppLifecycleState` is not used: it follows the Flutter view, and adds
/// steps the platform never reported.
///
/// Each event has exactly one attribute and uses the native timestamp. A state
/// that repeats the last one sends nothing. The events are passive for the
/// session, except a `foreground` change: returning to the foreground is
/// meaningful activity, so it checks the session for expiry first and then
/// refreshes it.
///
/// A `background` event sends the open batch at once: the app may be
/// suspended, frozen or killed before the next interval. On iOS the plugin
/// holds a background task for it, and the integration reports when every
/// transport has finished with every batch sent so far, so the task can end.
class AppLifecycleIntegration implements Disposable {
  /// Creates an integration that reads the native lifecycle stream.
  ///
  /// [reportBackgroundFlush] tells iOS that every batch sent up to the
  /// `background` record observed at the given time has been handed off.
  AppLifecycleIntegration({
    required TelemetryRouter telemetryRouter,
    required SessionManager sessionManager,
    BatchTransportResolver? transportResolver,
    Stream<Object?> Function()? openStream,
    Future<void> Function(int timestampMillis)? reportBackgroundFlush,
  }) : _telemetryRouter = telemetryRouter,
       _sessionManager = sessionManager,
       _transportResolver = transportResolver ?? (() => null),
       _openStream =
           openStream ??
           (() => const EventChannel(channelName).receiveBroadcastStream()),
       _reportBackgroundFlush =
           reportBackgroundFlush ??
           ((timestampMillis) => FaroNativeMethods().backgroundFlushFinished(
             timestampMillis: timestampMillis,
           ));

  /// The event channel the native side streams lifecycle states on.
  static const channelName = 'faro/app_lifecycle';

  /// The OpenTelemetry event name.
  static const eventName = 'device.app.lifecycle';

  /// The value that marks a return to the foreground on both platforms.
  static const foregroundState = 'foreground';

  /// The value after which the batch is sent at once, on both platforms.
  static const backgroundState = 'background';

  final TelemetryRouter _telemetryRouter;
  final SessionManager _sessionManager;
  final BatchTransportResolver _transportResolver;
  final Stream<Object?> Function() _openStream;
  final Future<void> Function(int timestampMillis) _reportBackgroundFlush;
  StreamSubscription<Object?>? _subscription;
  AppLifecyclePlatform? _platform;
  String? _lastState;

  /// Starts listening for [platform]'s lifecycle. Calling it again does
  /// nothing until [dispose].
  void start(AppLifecyclePlatform platform) {
    if (_subscription != null) {
      return;
    }
    _platform = platform;
    _subscription = _openStream().listen(
      _onNativeRecord,
      onError: (Object error) {
        log('Faro: app lifecycle stream failed: $error');
      },
    );
  }

  void _onNativeRecord(Object? record) {
    if (record is! Map) {
      return;
    }
    final state = record['state'];
    final timestampMillis = record['timestampMillis'];
    if (state is! String || timestampMillis is! int) {
      return;
    }
    onState(
      state,
      DateTime.fromMillisecondsSinceEpoch(timestampMillis, isUtc: true),
      isStartingState: record['isStartingState'] == true,
    );
  }

  /// Emits [state], observed at [observedAt], unless it repeats the last one.
  ///
  /// [isStartingState] marks the process's first state.
  void onState(
    String state,
    DateTime observedAt, {
    bool isStartingState = false,
  }) {
    final platform = _platform;
    if (platform == null || state == _lastState) {
      return;
    }
    _lastState = state;
    // The starting state never counts as a return, even when the app starts
    // in the foreground.
    if (!isStartingState && state == foregroundState) {
      _sessionManager.checkSession(activity: SessionActivityKind.meaningful);
    }
    final event = Event(eventName, attributes: {platform.stateAttribute: state})
      ..timestamp = observedAt.toUtc().toIso8601String();
    // Like `session_start`, the event describes the app, not the user action
    // in progress, so it is not buffered with one.
    _telemetryRouter.ingest(
      TelemetryItem.fromEvent(event),
      activity: SessionActivityKind.passive,
      skipBuffer: true,
    );
    if (state == backgroundState) {
      unawaited(_sendAfterBackground(platform, observedAt));
    }
  }

  /// Sends the open batch and waits for every batch sent so far, then on iOS
  /// reports it, even when sending failed, so the background task held for
  /// this `background` ends.
  Future<void> _sendAfterBackground(
    AppLifecyclePlatform platform,
    DateTime observedAt,
  ) async {
    try {
      await _transportResolver()?.sendNow();
    } catch (error) {
      log(
        'Faro: sending the batch after background failed '
        '(${error.runtimeType}).',
      );
    }
    if (platform != AppLifecyclePlatform.ios) {
      return;
    }
    try {
      await _reportBackgroundFlush(observedAt.millisecondsSinceEpoch);
    } catch (error) {
      // iOS ends the task itself when its time runs out.
      log(
        'Faro: reporting the background flush failed '
        '(${error.runtimeType}).',
      );
    }
  }

  /// Stops listening. Invoked by dartypod when the init scope is cleared.
  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _subscription = null;
  }
}

/// Provides the [AppLifecycleIntegration] for the current `Faro.init`.
final appLifecycleIntegrationProvider = Provider<AppLifecycleIntegration>(
  (pod) => AppLifecycleIntegration(
    telemetryRouter: pod.resolve(telemetryRouterProvider),
    sessionManager: pod.resolve(sessionManagerProvider),
    transportResolver: pod.resolve(batchTransportResolverProvider),
  ),
  scope: faroInitScope,
);
