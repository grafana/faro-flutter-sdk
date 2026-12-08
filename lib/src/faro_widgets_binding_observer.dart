import 'dart:async';

import 'package:faro/src/faro.dart';
import 'package:faro/src/integrations/native_integration.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/session/session_manager.dart';
import 'package:flutter/widgets.dart';

/// Reports lifecycle telemetry and resumes pending SDK work on foregrounding.
class FaroWidgetsBindingObserver extends WidgetsBindingObserver {
  /// Connects session transitions with background and foreground callbacks.
  FaroWidgetsBindingObserver({
    required NativeIntegration nativeIntegration,
    required SessionManager sessionManager,
    required Future<void> Function() onAppBackgrounded,
    bool reportWarmStart = true,
    Future<void> Function()? onAppForegrounded,
  }) : _nativeIntegration = nativeIntegration,
       _sessionManager = sessionManager,
       _onAppBackgrounded = onAppBackgrounded,
       _reportWarmStart = reportWarmStart,
       _onAppForegrounded = onAppForegrounded;

  final NativeIntegration _nativeIntegration;

  /// Whether returning to the foreground also reports a warm start.
  ///
  /// Turned off on web, where the measurement would only cover the time to the
  /// next frame and is not comparable with mobile.
  final bool _reportWarmStart;
  final SessionManager _sessionManager;
  final Future<void> Function() _onAppBackgrounded;
  final Future<void> Function()? _onAppForegrounded;
  AppLifecycleState? _previousState;

  /// Whether the app has left the foreground since it last resumed.
  ///
  /// A foreground return is meaningful session activity and may also be a warm
  /// start. Requiring a prior background state excludes the `resumed` callback
  /// that merely completes app launch and transient focus changes.
  bool _hasLeftForeground = false;

  // A post-frame callback cannot be removed once it has been queued.
  Object? _pendingWarmReturn;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    final backgrounded = _isOutOfForeground(state);
    if (backgrounded || state == AppLifecycleState.detached) {
      _pendingWarmReturn = null;
    }
    if (backgrounded) {
      _hasLeftForeground = true;
    } else if (state == AppLifecycleState.resumed && _hasLeftForeground) {
      _sessionManager.checkSession(activity: SessionActivityKind.meaningful);
      _hasLeftForeground = false;
      if (_reportWarmStart) {
        final warmReturn = Object();
        _pendingWarmReturn = warmReturn;
        _nativeIntegration.setWarmStart();
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (identical(_pendingWarmReturn, warmReturn)) {
            _pendingWarmReturn = null;
            unawaited(_nativeIntegration.getWarmStart());
          }
        });
      }
    }

    Faro().pushEvent(
      'app_lifecycle_changed',
      attributes: {
        'fromState': _previousState?.name ?? '',
        'toState': state.name,
      },
    );
    if (state != AppLifecycleState.resumed) {
      unawaited(_onAppBackgrounded());
    } else {
      final onForegrounded = _onAppForegrounded;
      if (onForegrounded != null) unawaited(onForegrounded());
    }
    _previousState = state;
  }

  /// Whether [state] means the app is no longer showing.
  ///
  /// `inactive` is excluded on purpose: the app is still frontmost and merely
  /// not receiving events, which is what a notification banner or a glance at
  /// the app switcher looks like. Returning from one of those is not a warm
  /// start. `detached` by itself is not a background transition: the engine
  /// also starts in that state before it has a view.
  static bool _isOutOfForeground(AppLifecycleState state) =>
      state == AppLifecycleState.paused || state == AppLifecycleState.hidden;
}
