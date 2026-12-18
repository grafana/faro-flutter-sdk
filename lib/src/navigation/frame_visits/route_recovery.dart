import 'dart:async';
import 'dart:developer' as dev;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:flutter/widgets.dart';

/// For one opaque Navigator. Leave every transition interval unreported.
/// Only Flutter navigation state and the consumer's matched observations
/// can open a *new* interval.
class RouteRecovery extends NavigatorObserver {
  RouteRecovery(
    this.onChange, {
    NavigatorState? root,
    this.onGesture,
    this.onUncovered,
  }) : _root = root;
  NavigatorState? _root;
  final VoidCallback? onGesture;
  final VoidCallback? onUncovered;
  NavigatorState? get observedNavigator => _root ?? navigator;
  final void Function(String, int) onChange;

  PageRoute<dynamic>? _top;
  final _popups = <PopupRoute<dynamic>>[];
  final _exiting = Set<PopupRoute<dynamic>>.identity();
  bool get covered => _popups.isNotEmpty || _exiting.isNotEmpty;
  Animation<double>? _primary;
  AnimationStatusListener? _listener;
  final _leaving = <PageRoute<dynamic>>{};
  (String, Route<dynamic>, Route<dynamic>)? _change;
  int _epoch = 0;
  int? _settled;
  bool _waiting = false;
  bool _closed = false;
  bool _gesture = false;
  bool _needsStart = false;
  String? _name;

  bool get closed => _closed;

  bool get waiting => _waiting;
  String? get name => _name;

  void _detach() {
    final cb = _listener;
    if (cb != null) _primary?.removeStatusListener(cb);
    _listener = null;
    _primary = null;
  }

  void dispose() {
    _closed = true;
    _root = null;
    _detach();
    _leaving.clear();
    _change = null;
    _top = null;
    _popups.clear();
    _exiting.clear();
    _name = null;
    _settled = null;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) _change = ('push', route, previousRoute);
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (newRoute != null && oldRoute != null) {
      _change = ('replace', newRoute, oldRoute);
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (previousRoute != null) _change = ('pop', previousRoute, route);
  }

  void _block() {
    _waiting = true;
    _settled = null;
  }

  @override
  void didStartUserGesture(
    Route<dynamic> route,
    Route<dynamic>? previousRoute,
  ) {
    _gesture = true;
    onGesture?.call();
    _block();
  }

  @override
  void didStopUserGesture() {
    _gesture = false;
    _check();
  }

  bool get _stable {
    final top = _top;
    return !_closed &&
        !covered &&
        !_gesture &&
        _leaving.isEmpty &&
        top != null &&
        top.isCurrent &&
        top.isActive &&
        top.opaque &&
        top.navigator != null &&
        identical(top.navigator, observedNavigator) &&
        top.settings.name == _name &&
        observedNavigator?.userGestureInProgress == false &&
        top.animation?.status == AnimationStatus.completed &&
        top.secondaryAnimation?.status == AnimationStatus.dismissed;
  }

  void _check() {
    if (_closed) return;
    if (!_stable) {
      if (!_waiting || _settled != null) _block();
      return;
    }
    if (_waiting && _settled == null) {
      _settled = dev.Timeline.now;
    }
  }

  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) {
    final top = topRoute;
    final previous = previousTopRoute;
    if (_closed || (previous == null && _root == null)) return;
    final change = _change;
    _change = null;
    // A popped dialog can still be fading when its result handler navigates.
    // Follow the new page, but keep coverage blocked until all exits finish.
    if (_popups.isNotEmpty || top is PopupRoute) {
      final expected = _popups.lastOrNull ?? _top;
      if (previous == null ||
          !identical(previous, expected) ||
          !identical(change?.$2, top) ||
          !identical(change?.$3, previous)) {
        dispose();
        return;
      }
      if (change?.$1 == 'push' && top is PopupRoute) {
        _popups.add(top);
        _block();
        return;
      }
      if (change?.$1 != 'pop' || _popups.isEmpty) {
        dispose();
        return;
      }
      final popup = _popups.removeLast();
      if (!identical(top, _popups.lastOrNull ?? _top)) {
        dispose();
        return;
      }
      // didPop precedes overlay removal. Multiple exits can finish out of
      // order or while another popup is entering on the same page.
      _exiting.add(popup);
      unawaited(
        popup.completed.then<void>((_) {
          if (_closed || !_exiting.remove(popup) || covered) return;
          final page = _top;
          if (page != null &&
              page.isCurrent &&
              identical(page.navigator, observedNavigator)) {
            onUncovered?.call();
          }
        }),
      );
      return;
    }
    if (_exiting.isNotEmpty && !identical(previous, _top)) {
      dispose();
      return;
    }
    _detach();
    final epoch = ++_epoch;
    final now = dev.Timeline.now;
    _block();
    _top = null;
    _name = null;
    if (top is! PageRoute ||
        !top.opaque ||
        (previous != null &&
            (change == null ||
                !identical(change.$2, top) ||
                !identical(change.$3, previous) ||
                previous is! PageRoute ||
                !previous.opaque)) ||
        top.settings.name?.isNotEmpty != true) {
      // An unsupported overlay may outlive the next route notification.
      dispose();
      return;
    }
    _top = top;
    _name = top.settings.name;
    onChange(_name!, now);
    // A pushed page hides its predecessor. Waiting for that page's
    // disposal would stall forever. A pop or replacement actually removes it.
    if (previous is PageRoute &&
        change?.$1 != 'push' &&
        _leaving.add(previous)) {
      previous.completed.then((_) {
        if (_closed || !_leaving.remove(previous)) return;
        // Only re-evaluate the current route. A superseded completion must
        // never restore the old owner or bypass a newer animation.
        _check();
      });
    }
    _primary = top.animation;
    void listen(AnimationStatus status) {
      if (_closed || epoch != _epoch) return;
      _check();
    }

    _listener = listen;
    _primary?.addStatusListener(listen);
    _check();
  }

  /// A gap in either callback stream invalidates the old baseline.
  void interrupted() {
    _needsStart = true;
    _block();
    _check();
  }

  /// Returns the route generation only when a settled interval opens.
  int? cut(VisitProbe p, int now, DateTime utc) {
    if (!p.observing) return null;
    if (!_closed && _top != null && _epoch != 0) _check();
    if (_closed || _waiting) {
      p.withholdOpen();
      final settled = _settled;
      if (_closed || settled == null || !_stable) return null;
      final witness = p.confirmedAfter(settled, now);
      if (witness == null) return null;
      if (_needsStart) {
        p.start(now, _name!);
        _needsStart = false;
      } else {
        p.navigate(now, _name!);
      }
      if (!p.observing) return null;
      _waiting = false;
      _settled = null;
      return _epoch;
    }
    p.cut(now, utc);
    return null;
  }
}
