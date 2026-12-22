import 'dart:async';

import 'package:faro/src/integrations/native_integration.dart';
import 'package:flutter/widgets.dart';

/// Measures warm starts and resumes pending SDK work on foregrounding.
///
/// It reports no lifecycle events. Flutter's
/// `AppLifecycleState` follows the Flutter view: on iOS a full-screen native
/// screen over it reads as leaving the app. `device.app.lifecycle` and the
/// session return come from the native lifecycle instead (see
/// `AppLifecycleIntegration`). Where that doesn't run, on web and desktop,
/// `onReturnToForeground` handles the session return.
class FaroWidgetsBindingObserver extends WidgetsBindingObserver {
  /// Connects background and foreground callbacks.
  FaroWidgetsBindingObserver({
    required NativeIntegration nativeIntegration,
    required Future<void> Function() onAppBackgrounded,
    void Function()? onReturnToForeground,
    bool reportWarmStart = true,
    Future<void> Function()? onAppForegrounded,
  }) : _nativeIntegration = nativeIntegration,
       _onAppBackgrounded = onAppBackgrounded,
       _onReturnToForeground = onReturnToForeground,
       _reportWarmStart = reportWarmStart,
       _onAppForegrounded = onAppForegrounded;

  final NativeIntegration _nativeIntegration;

  /// Whether returning to the foreground also reports a warm start.
  ///
  /// Turned off on web, where the measurement would only cover the time to the
  /// next frame and is not comparable with mobile.
  final bool _reportWarmStart;
  final Future<void> Function() _onAppBackgrounded;

  /// Called when the app returns after it left the foreground, unlike
  /// [_onAppForegrounded], which every `resumed` calls.
  final void Function()? _onReturnToForeground;
  final Future<void> Function()? _onAppForegrounded;

  /// Whether the app has left the foreground since it last resumed.
  ///
  /// A foreground return may be a warm start. Requiring a prior background
  /// state excludes the `resumed` callback that merely completes app launch
  /// and transient focus changes.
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
      _hasLeftForeground = false;
      _onReturnToForeground?.call();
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
    if (state != AppLifecycleState.resumed) {
      unawaited(_onAppBackgrounded());
    } else {
      final onForegrounded = _onAppForegrounded;
      if (onForegrounded != null) unawaited(onForegrounded());
    }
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
