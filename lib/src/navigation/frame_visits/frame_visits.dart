import 'dart:async';
import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/src/core/pod.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/faro_navigation_observer.dart';
import 'package:faro/src/models/models.dart';
import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:faro/src/navigation/frame_visits/observer.dart';
import 'package:faro/src/navigation/frame_visits/route_recovery.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/session/session_manager.dart';
import 'package:faro/src/transport/batch_transport.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:uuid/uuid.dart';

/// Counts Flutter draw dispatches independently of the frame listeners.
///
/// Mix this into the app's binding before Flutter initializes. It never
/// schedules a frame and does not interpret a dispatch as a rendered frame.
mixin FaroFrameBinding on WidgetsBinding {
  int _drawSequence = 0;

  @override
  void handleDrawFrame() {
    _drawSequence++;
    super.handleDrawFrame();
  }
}

/// One foreground Flutter surface, one observed Navigator. The timing stream
/// describes the whole engine, not individual routes or embedded native views.
class FrameVisits with WidgetsBindingObserver {
  FrameVisits._(NavigatorState navigator) {
    routes = RouteRecovery(
      _change,
      root: navigator,
      onGesture: () => _guard?.probe.withholdOpen(),
      onUncovered: () {
        if (!identical(_owner, this)) return;
        // After the popup's exit the engine can go idle. Register before
        // the next draw so it can establish coverage, not one frame later.
        if (_binding.schedulerPhase == SchedulerPhase.idle) {
          _stop();
          _start();
        } else {
          restart();
        }
      },
    );
    _binding.addObserver(this);
  }

  static FrameVisits? _owner;

  /// Only replace the Android sampler if the app installed the binding.
  static bool get enabled =>
      Faro().config?.enableFlutterFrameReporting == true &&
      WidgetsBinding.instance is FaroFrameBinding;

  // Detaching the second observer must not make a third one look unique.
  // Do not retain discarded tabs, including those with no subsequent pops.
  static final _observed = <WeakReference<NavigatorState>>[];
  // A second root can outlive its predecessor. Only its next matched push
  // from the refused initial page can start a fresh ownership interval.
  // The Navigator can survive an observer rebuild. Don't retain its routes.
  static final _deferred =
      Expando<
        (WeakReference<Route<dynamic>>, WeakReference<Route<dynamic>>?)
      >();
  bool _ambiguous = false;
  static final _slot = PersistentSlot(
    WidgetsBinding.instance,
    // After opt-out there is no timing or post-frame listener to notice
    // that the Navigator was removed. Do not retain its routes until resume.
    onIdleDraw: () {
      final visits = _owner;
      if (visits != null && !visits._attached) detach();
    },
  );
  final _binding = _slot.binding;
  final _session = pod.resolve(sessionManagerProvider);
  late final RouteRecovery routes;
  GuardedVisit? _guard;
  Timer? _timer;
  String? _sessionId;
  int _generation = 0;
  ui.TimingsCallback? _listener;
  VoidCallback? _frameStart;
  bool _manual = false;

  @visibleForTesting
  static FrameVisits? get active => _owner;
  @visibleForTesting
  GuardedVisit? get guard => _guard;

  static RouteRecovery? routesFor(NavigatorObserver owner) {
    final routes = _owner?.routes;
    // Rebuilding a widget can replace its observer without replacing the
    // Navigator or its routes. A detached observer cannot forward changes.
    final nav = owner.navigator;
    if (nav == null || !identical(routes?.observedNavigator, nav)) return null;
    return _unique(nav) ? routes : null;
  }

  static void didPush(
    NavigatorObserver owner,
    Route<dynamic> route,
    Route<dynamic>? previous,
  ) {
    final navigator = owner.navigator;
    if (navigator == null) return;
    routesFor(owner)?.didPush(route, previous);
    final pending = _deferred[navigator];
    if (pending != null) {
      _deferred[navigator] =
          previous != null && identical(pending.$1.target, previous)
          ? (pending.$1, WeakReference(route))
          : null;
    }
  }

  static void didRemove(
    NavigatorObserver owner,
    Route<dynamic> route,
    Route<dynamic>? previous,
  ) {
    final navigator = owner.navigator;
    if (navigator == null || previous == null || !previous.isCurrent) return;
    final routes = routesFor(owner);
    if (routes == null) return;
    routes.didPop(route, previous);
    // Plain Navigator removals don't emit view_changed. Restore the revealed
    // page's metadata so its next frames don't inherit the removed view.
    final name = previous.settings.name;
    if (name != null &&
        _owner?._ambiguous == false &&
        _onstage(navigator) &&
        Faro().meta.view?.name == route.settings.name) {
      Faro().setViewMeta(name: name);
    }
  }

  static bool _unique(NavigatorState nav) =>
      nav.widget.observers.whereType<FaroNavigationObserver>().length == 1;

  bool get _attached {
    final nav = routes.observedNavigator;
    return nav != null && nav.mounted && _unique(nav);
  }

  // IndexedStack's internal visibility wrappers vary across Flutter releases.
  // Check its public children without registering an inherited dependency
  // from a frame callback. A reused child instance is ambiguous.
  static bool _inSelectedBranch(
    NavigatorState nav,
    Element ancestor,
    IndexedStack stack,
  ) {
    final index = stack.index;
    if (index == null || index < 0 || index >= stack.children.length) {
      return false;
    }
    final selected = stack.children[index];
    for (var i = 0; i < stack.children.length; i++) {
      if (i != index && identical(stack.children[i], selected)) return false;
    }
    if (identical(nav.widget, selected)) return true;
    var found = false;
    nav.context.visitAncestorElements((element) {
      if (identical(element, ancestor)) return false;
      found = identical(element.widget, selected);
      return !found;
    });
    return found;
  }

  static bool _onstage(NavigatorState nav) {
    var visible = true;
    nav.context.visitAncestorElements((element) {
      final widget = element.widget;
      if ((widget is Offstage && widget.offstage) ||
          (widget is Visibility && !widget.visible) ||
          (widget is IndexedStack &&
              !_inSelectedBranch(nav, element, widget))) {
        visible = false;
      }
      return visible;
    });
    return visible;
  }

  static void changedTop(
    NavigatorObserver owner,
    Route<dynamic> top,
    Route<dynamic>? previous, {
    required bool trackedByRouter,
  }) {
    if (kIsWeb ||
        (defaultTargetPlatform != TargetPlatform.android &&
            defaultTargetPlatform != TargetPlatform.iOS)) {
      return;
    }
    final navigator = owner.navigator;
    if (navigator == null || !navigator.mounted) return;
    final pending = _deferred[navigator];
    _deferred[navigator] = null;
    _observed.removeWhere((ref) => ref.target?.mounted != true);
    if (!_observed.any((ref) => identical(ref.target, navigator))) {
      _observed.add(WeakReference(navigator));
    }
    if (_owner?._attached == false) detach();
    final active = _owner;
    if (previous == null &&
        _observed.length > 1 &&
        !trackedByRouter &&
        _unique(navigator) &&
        top is PageRoute &&
        top.opaque &&
        top.settings.name?.isNotEmpty == true) {
      _deferred[navigator] = (WeakReference(top), null);
    }
    if (active != null &&
        !identical(active.routes.observedNavigator, navigator)) {
      active._ambiguous = true;
      active._stop();
      return;
    }
    if (trackedByRouter || !_unique(navigator)) {
      detach();
      return;
    }
    final resumedPush =
        active == null &&
        pending != null &&
        previous is PageRoute &&
        identical(previous, pending.$1.target) &&
        identical(top, pending.$2?.target) &&
        previous.isActive &&
        previous.animation?.status == AnimationStatus.completed &&
        identical(previous.navigator, navigator) &&
        top is PageRoute &&
        top.opaque &&
        identical(top.navigator, navigator);
    if (active == null &&
        ((previous != null && !resumedPush) ||
            _observed.length != 1 ||
            navigator.context.findAncestorStateOfType<NavigatorState>() !=
                null)) {
      return;
    }
    final visits = _owner ??= FrameVisits._(navigator);
    visits._ambiguous = _observed.length != 1 || !_onstage(navigator);
    if (resumedPush) visits.routes.didPush(top, previous);
    visits.routes.didChangeTop(top, previous);
    if (visits.routes.closed) {
      detach();
    } else if (visits._ambiguous || visits.routes.covered) {
      visits._stop();
    } else if (visits._guard == null) {
      // A prior eligibility mismatch can leave the route alive but unarmed.
      restart();
    }
  }

  static void suspend() => _owner?._stop();

  static void restart() {
    final visits = _owner;
    if (visits == null) return;
    visits._stop();
    final generation = visits._generation;
    // Attaching during build could observe the post but miss its draw.
    visits._binding.addPostFrameCallback((_) {
      if (visits._generation == generation) visits._start();
    });
  }

  static void detach() {
    final visits = _owner;
    if (visits == null) return;
    _owner = null;
    visits._stop();
    visits.routes.dispose();
    visits._binding.removeObserver(visits);
  }

  bool get _eligible =>
      identical(this, _owner) &&
      !_ambiguous &&
      (_frameStart == null ||
          identical(
            _binding.platformDispatcher.onFrameDataChanged,
            _frameStart,
          )) &&
      !routes.closed &&
      !routes.covered &&
      _attached &&
      _onstage(routes.observedNavigator!) &&
      _binding.lifecycleState == AppLifecycleState.resumed &&
      _binding.platformDispatcher.views.length == 1 &&
      _binding.renderViews.length == 1 &&
      Faro().enableDataCollection &&
      Faro().isSampled &&
      Faro().meta.view?.name == routes.name &&
      _session.currentSessionId == _sessionId &&
      Faro().meta.session?.id == _sessionId;

  @visibleForTesting
  void useManualFrames() {
    _stop();
    _manual = true;
    _start();
  }

  void _start() {
    if (!_attached) return detach();
    _sessionId = _session.currentSessionId;
    if (!_eligible) return;
    final binding = _binding;
    if (!_manual && binding is! FaroFrameBinding) return;
    final dispatcher = _binding.platformDispatcher;
    // This is a single-owner hook. Never override another observer or
    // forward it in the SDK's zone.
    if (!_manual && dispatcher.onFrameDataChanged != null) return;
    _arm();
    if (_manual) return;
    final clock = binding as FaroFrameBinding;
    var confirmedDraw = clock._drawSequence;
    final generation = _generation;
    // An engine frame can be missing from all three SDK callbacks. Require
    // each start to reach its post before accepting the next frame. IDs are
    // keys, not counters: in particular iOS can skip numbers.
    int? started;
    void begin() {
      if (_generation != generation) return;
      if (!identical(dispatcher.onFrameDataChanged, _frameStart)) {
        return _stop();
      }
      // If every listener missed a frame, the binding still dispatched it.
      // Never interpret a gap in engine frame numbers as a missing draw.
      if (started != null || clock._drawSequence != confirmedDraw) {
        return restart();
      }
      started = dispatcher.frameData.frameNumber;
    }

    _frameStart = begin;
    dispatcher.onFrameDataChanged = begin;
    void listen(List<ui.FrameTiming> batch) {
      if (_generation != generation) return;
      // An older timing may arrive during idle, before the next begin.
      if (clock._drawSequence != confirmedDraw && _eligible) {
        return restart();
      }
      accept(batch);
    }

    _listener = listen;
    _binding.addTimingsCallback(listen);
    void post(Duration _) {
      if (_generation != generation) return;
      if (!_eligible) return _attached ? _stop() : detach();
      final id = dispatcher.frameData.frameNumber;
      if (started != id || clock._drawSequence != confirmedDraw + 1) {
        return restart();
      }
      started = null;
      _guard?.onPost(id);
      // Even a matched start/post pair cannot replace the missing draw.
      if (_guard?.loss == 'missing draw') return restart();
      confirmedDraw = clock._drawSequence;
      _binding.addPostFrameCallback(post);
    }

    _binding.addPostFrameCallback(post);
  }

  FrameContext _capture() => (
    meta: Meta.fromJson(Faro().meta.toFaroJson()),
    device: pod.resolve(batchTransportProvider)?.captureDynamicDeviceState(),
  );

  void _arm([ui.FrameTiming? discarded]) {
    _cancelTimer();
    routes.interrupted();
    final probe = VisitProbe(
      sessionId: _session.currentSessionId,
      platform: defaultTargetPlatform.name.toLowerCase(),
      nextId: const Uuid().v4,
      capture: _capture,
    );
    final slot = _manual ? PersistentSlot.manual(_binding) : _slot;
    final guard = switch (discarded) {
      final timing? => GuardedVisit.afterGap(probe, slot, timing),
      null when _manual => GuardedVisit(probe, slot),
      null => GuardedVisit.atAttachment(
        probe,
        slot,
        _binding.platformDispatcher.frameData.frameNumber,
      ),
    };
    _guard = guard;
    slot.install(guard);
  }

  void _change(String name, int at) {
    final probe = _guard?.probe;
    if (probe == null) return;
    // Seal only a settled interval. The next ordered timing must still prove
    // the boundary and can invalidate it if a slow frame crossed the change.
    if (_timer != null) probe.cut(at, DateTime.now().toUtc());
    _cancelTimer();
    probe.navigate(at, name);
  }

  void accept(List<ui.FrameTiming> batch) {
    final current = _guard;
    if (current == null) return;
    if (!_eligible) return _stop();
    final reports = current.onTimings(batch);
    if (current.probe.missedTimings) current.stop('missing timing');
    if ((current.loss == 'missing post' || current.loss == 'missing timing') &&
        batch.isNotEmpty) {
      _arm(batch.last);
      return;
    }
    if (!current.usable) return _stop();
    if (routes.waiting) cut();
    for (final report in reports) {
      _session.checkSession(activity: SessionActivityKind.passive);
      if (!identical(current, _guard) || !_eligible) return;
      final transport = pod.resolve(batchTransportProvider);
      if (transport == null) return;
      // A private pair has its own capture metadata. Never change the open
      // batch or attribute late frame events to the current user action.
      unawaited(transport.flush(report.payload, capture: report.device));
    }
  }

  void cut() {
    if (identical(this, _owner) && !_attached) return detach();
    final current = _guard;
    if (current == null) return;
    if (!_eligible) return _stop();
    if (!current.usable) {
      if (current.loss != 'missing post') _stop();
      return;
    }
    routes.cut(current.probe, dev.Timeline.now, DateTime.now().toUtc());
    if (routes.waiting) {
      _cancelTimer();
    } else {
      _timer ??= Timer.periodic(const Duration(seconds: 30), (_) => cut());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      restart();
    } else {
      _stop();
    }
  }

  @override
  void didChangeMetrics() => restart();

  void _cancelTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _stop() {
    _generation++;
    final dispatcher = _binding.platformDispatcher;
    if (_frameStart != null &&
        identical(dispatcher.onFrameDataChanged, _frameStart)) {
      dispatcher.onFrameDataChanged = null;
    }
    _frameStart = null;
    _cancelTimer();
    _guard?.stop();
    _guard = null;
    final listener = _listener;
    if (listener != null) _binding.removeTimingsCallback(listener);
    _listener = null;
    _sessionId = null;
  }
}
