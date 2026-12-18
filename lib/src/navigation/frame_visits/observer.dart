import 'dart:developer' as dev;
import 'dart:ui' as ui;

import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:flutter/widgets.dart';

/// Flutter has no removePersistentFrameCallback. Reuse one listener and
/// release its current observer whenever collection stops.
class PersistentSlot {
  PersistentSlot(this.binding, {VoidCallback? onIdleDraw}) {
    binding.addPersistentFrameCallback((_) {
      final active = _active;
      if (active == null) {
        onIdleDraw?.call();
      } else {
        active.onDraw(binding.platformDispatcher.frameData.frameNumber);
      }
    });
  }

  PersistentSlot.manual(this.binding);

  final WidgetsBinding binding;
  GuardedVisit? _active;

  void install(GuardedVisit observer) {
    _active?.stop();
    _active = observer;
    binding.addObserver(observer);
  }

  void clear(GuardedVisit observer) {
    if (identical(observer, _active)) {
      _active = null;
      binding.removeObserver(observer);
    }
  }
}

class GuardedVisit with WidgetsBindingObserver {
  GuardedVisit(this.probe, this.slot)
    : _view = slot.binding.platformDispatcher.views.single,
      _installedUs = null;

  // A timing batch may include frames submitted before subscription. Bound
  // this prefix by both the engine's last frame ID and the attachment clock.
  GuardedVisit.atAttachment(this.probe, this.slot, int through)
    : _view = slot.binding.platformDispatcher.views.single,
      _initialThrough = through >= 0 ? through : null,
      _installedUs = dev.Timeline.now;

  GuardedVisit.afterGap(this.probe, this.slot, ui.FrameTiming discarded)
    : _view = slot.binding.platformDispatcher.views.single,
      _discarded = fromFrame(discarded),
      _installedUs = dev.Timeline.now;

  final ui.FlutterView _view;
  int? _initialThrough;
  Timing? _discarded;
  final int? _installedUs;
  int? _firstDraw;
  int _skipped = 0;
  int get skipped => _skipped;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) stop('lifecycle');
  }

  @override
  void didChangeMetrics() => stop('metrics');

  final VisitProbe probe;
  final PersistentSlot slot;
  int? _pending;
  int? _previous;
  bool active = true;
  String? loss;

  void stop([String? reason]) {
    if (!active) return;
    active = false;
    loss = reason;
    slot.clear(this);
    probe.dispose();
  }

  bool get usable {
    if (!active) return false;
    if (!probe.observing) {
      stop('capture ended');
      return false;
    }
    final b = slot.binding;
    if (b.renderViews.length != 1 ||
        b.platformDispatcher.views.length != 1 ||
        !identical(_view, b.platformDispatcher.views.single) ||
        b.lifecycleState != AppLifecycleState.resumed ||
        !b.framesEnabled ||
        !b.sendFramesToEngine) {
      stop('unsupported state');
      return false;
    }
    return true;
  }

  void onDraw(int id) {
    if (!usable) return;
    if (_pending != null) return stop('missing post');
    if (_previous != null && _previous! >= id) return stop('ambiguous draw');
    if (_firstDraw == null &&
        ((_initialThrough != null && id <= _initialThrough!) ||
            (_discarded != null && id <= _discarded!.id))) {
      return stop('ambiguous restart draw');
    }
    _firstDraw ??= id;
    _pending = id;
  }

  void onPost(int id) {
    if (!usable) return;
    if (_pending != id) return stop('missing draw');
    _previous = id;
    _pending = null;
    probe.post(dev.Timeline.now, id);
  }

  List<FrameReport> onTimings(List<ui.FrameTiming> ts) {
    if (!usable) return const [];
    if (_pending != null) {
      // Only the timing of this exact pending draw proves its post was
      // missed. Discard the entire batch. Other mismatches stay terminal.
      final last = ts.isEmpty ? null : fromFrame(ts.last);
      final confirmed =
          last != null &&
          last.id == _pending &&
          last.id >= 0 &&
          lower(last) >= 0 &&
          last.buildUs <= last.builtUs &&
          last.builtUs <= last.rasterUs &&
          last.rasterUs <= last.endUs &&
          upper(last) <= dev.Timeline.now;
      stop(confirmed ? 'missing post' : 'unmatched draw');
      return const [];
    }
    final now = dev.Timeline.now;
    final installed = _installedUs;
    final through = _initialThrough;
    if (installed == null ||
        (through == null && _discarded == null) ||
        ts.isEmpty) {
      return probe.timings(now, ts.map(fromFrame));
    }
    // A frame drawn before this listener existed can finish rasterizing
    // after it attached. Never use one of those frames as proof of coverage.
    var i = 0;
    for (final timing in ts) {
      final f = fromFrame(timing);
      final prior = _discarded;
      if (f.id < 0 ||
          (prior != null &&
              (prior.id < 0 ||
                  f.id <= prior.id ||
                  f.startUs < prior.startUs ||
                  f.buildUs < prior.buildUs ||
                  f.rasterUs < prior.rasterUs ||
                  f.endUs < prior.endUs)) ||
          lower(f) < 0 ||
          f.buildUs > f.builtUs ||
          f.builtUs > f.rasterUs ||
          f.rasterUs > f.endUs ||
          upper(f) > now) {
        stop('ambiguous restart');
        return const [];
      }
      if (_firstDraw != null && f.id >= _firstDraw!) {
        if (through != null && f.buildUs < installed) {
          stop('ambiguous first draw');
          return const [];
        }
        _initialThrough = null;
        _discarded = null;
        break;
      }
      // Only pre-draw frames can be skipped here. At or after the first
      // draw the probe must match posts, including loss of its first batch.
      // We attach during post-frame. That draw may still be rasterizing
      // when the listener starts. Its ID and completed build must both
      // predate registration. Never use that timing as a fresh witness.
      // An iOS prediction can be later than raster finish. Discard that
      // pre-attachment draw too, without treating it as a duration.
      if (through != null &&
          (f.id > through || (probe.platform != 'ios' && f.spanUs <= 0))) {
        stop('unproven prefix');
        return const [];
      }
      if (f.builtUs >= installed || _skipped >= 256) {
        stop('missing restart draw');
        return const [];
      }
      _discarded = f;
      _skipped++;
      i++;
    }
    if (i == ts.length) return const [];
    return probe.timings(now, ts.skip(i).map(fromFrame));
  }
}

Timing fromFrame(ui.FrameTiming f) => (
  id: f.frameNumber,
  startUs: f.timestampInMicroseconds(ui.FramePhase.vsyncStart),
  buildUs: f.timestampInMicroseconds(ui.FramePhase.buildStart),
  builtUs: f.timestampInMicroseconds(ui.FramePhase.buildFinish),
  rasterUs: f.timestampInMicroseconds(ui.FramePhase.rasterStart),
  endUs: f.timestampInMicroseconds(ui.FramePhase.rasterFinish),
  spanUs: f.totalSpan.inMicroseconds,
);
