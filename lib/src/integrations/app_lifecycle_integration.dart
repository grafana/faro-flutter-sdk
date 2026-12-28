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
import 'package:flutter/widgets.dart';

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
///
/// Every engine in the process listens, because each has its own session and
/// batch. The native side picks one of them to send the event for each change:
/// the engine whose UI opened last, preferring one that is still open, or the
/// one that has listened the longest when none has had a UI. A headless engine
/// doesn't refresh its session on `foreground`: the user returned to the app,
/// not to it.
class AppLifecycleIntegration
    with WidgetsBindingObserver
    implements Disposable {
  /// Creates an integration that reads the native lifecycle stream.
  ///
  /// [reportBackgroundFlush] tells iOS that every batch sent up to the
  /// `background` record observed at the given time has been handed off.
  /// [reportView] tells iOS whether this engine shows a view.
  AppLifecycleIntegration({
    required TelemetryRouter telemetryRouter,
    required SessionManager sessionManager,
    BatchTransportResolver? transportResolver,
    Stream<Object?> Function()? openStream,
    Future<void> Function(int timestampMillis)? reportBackgroundFlush,
    Future<void> Function({required bool showsView})? reportView,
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
           )),
       _reportView =
           reportView ??
           (({required showsView}) =>
               FaroNativeMethods().engineShowsView(showsView: showsView));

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
  final Future<void> Function({required bool showsView}) _reportView;
  StreamSubscription<Object?>? _subscription;
  AppLifecyclePlatform? _platform;
  String? _lastState;

  /// Whether this engine shows a view, on iOS.
  bool _showsView = false;

  /// Whether the app returned and this engine is still to show its view, on
  /// iOS. The view can appear just after `foreground`.
  bool _returnAwaitsView = false;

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
    // Android knows it from the activity.
    if (platform == AppLifecyclePlatform.ios) {
      _reportViewIn(WidgetsBinding.instance.lifecycleState);
      WidgetsBinding.instance.addObserver(this);
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) =>
      _reportViewIn(state);

  /// Reports a view that appeared in this engine or is gone, if [state] says
  /// so.
  ///
  /// On iOS only a Flutter view controller sends an engine its lifecycle
  /// states, so a headless engine never gets one, and `detached` means the
  /// view controller is gone. The plugin can't ask for the view controller
  /// itself before Flutter 3.38.
  void _reportViewIn(AppLifecycleState? state) {
    final showsView = state != null && state != AppLifecycleState.detached;
    if (showsView == _showsView) {
      return;
    }
    _showsView = showsView;
    if (showsView && _returnAwaitsView) {
      _returnAwaitsView = false;
      _refreshSession();
    }
    unawaited(
      _reportView(showsView: showsView).catchError((Object error) {
        log('Faro: reporting the view failed (${error.runtimeType}).');
      }),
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
      sendsEvent: record['sendsEvent'] != false,
      hasUi: _platform == AppLifecyclePlatform.ios
          ? _showsView
          : record['hasUi'] != false,
    );
  }

  /// Handles [state], observed at [observedAt], unless it repeats the last one.
  ///
  /// [isStartingState] marks the process's first state. [sendsEvent] is false
  /// when another engine sends the event for it, and [hasUi] when this engine
  /// is headless.
  void onState(
    String state,
    DateTime observedAt, {
    bool isStartingState = false,
    bool sendsEvent = true,
    bool hasUi = true,
  }) {
    final platform = _platform;
    if (platform == null || state == _lastState) {
      return;
    }
    _lastState = state;
    // The starting state never counts as a return, even when the app starts
    // in the foreground.
    final isReturn = !isStartingState && state == foregroundState;
    if (isReturn && hasUi) {
      _refreshSession();
    } else if (state == backgroundState || isReturn) {
      _returnAwaitsView = isReturn && platform == AppLifecyclePlatform.ios;
    }
    if (sendsEvent) {
      final event = Event(
        eventName,
        attributes: {platform.stateAttribute: state},
      )..timestamp = observedAt.toUtc().toIso8601String();
      // Like `session_start`, the event describes the app, not the user action
      // in progress, so it is not buffered with one.
      _telemetryRouter.ingest(
        TelemetryItem.fromEvent(event),
        activity: SessionActivityKind.passive,
        skipBuffer: true,
      );
    }
    if (state == backgroundState) {
      unawaited(_sendAfterBackground(platform, observedAt));
    }
  }

  void _refreshSession() =>
      _sessionManager.checkSession(activity: SessionActivityKind.meaningful);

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
    WidgetsBinding.instance.removeObserver(this);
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
