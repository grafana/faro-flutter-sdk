import 'dart:collection';

import 'package:faro/src/device_info/dynamic_device_state_provider.dart';
import 'package:faro/src/models/models.dart';

typedef FrameContext = ({Meta meta, DynamicDeviceStateCapture? device});
typedef FrameReport = ({Payload payload, DynamicDeviceStateCapture device});

typedef Timing = ({
  int id,
  int startUs,
  int buildUs,
  int builtUs,
  int rasterUs,
  int endUs,
  int spanUs,
});
// This is a conservative ownership bracket only. Never substitute build time
// for the RFC duration, which is always rasterFinish - vsyncStart.
int lower(Timing f) => f.startUs < f.buildUs ? f.startUs : f.buildUs;
int upper(Timing f) => f.endUs > f.startUs ? f.endUs : f.startUs;
// On iOS vsync can be predicted. This is a veto
// only. Never publish a different duration under the same source name.
int _bucket(int us) => us <= 16000
    ? 0
    : us <= 700000
    ? 1
    : 2;
bool ambiguousBand(Timing frame) =>
    frame.buildUs < frame.startUs &&
    _bucket(frame.spanUs) != _bucket(frame.endUs - frame.buildUs);

typedef NextId = String Function();

/// Pairs draws with timings. A simultaneous loss on every stream is not
/// detectable, so these experimental reports do not assert v1 qualification.
class VisitProbe {
  VisitProbe({
    required this.sessionId,
    required this.platform,
    required this.nextId,
    this.capture,
  });

  final String sessionId;
  final String platform;
  final NextId nextId;
  final FrameContext Function()? capture;
  final _posts = Queue<int>();
  final _windows = Queue<_Window>();
  // A view can disappear before the timing that crossed into it arrives.
  // Keep the boundary even if we discard that view's incomplete tail.
  final _ownershipEdges = Queue<int>();
  int? _lastPost;
  int? _lastEvent;
  Timing? _last;
  bool _closed = false;
  bool _usableClock(Timing f) =>
      f.spanUs > 0 && (platform != 'ios' || !ambiguousBand(f));

  bool get observing => !_closed;

  bool _missedTimings = false;

  /// Only a valid batch that skipped known posts permits a fresh observer.
  bool get missedTimings => _missedTimings;

  /// Keep each listener closure bound to this instance. After any gap,
  /// session change, opt-out, second surface or lifecycle end, discard it.
  void dispose() {
    _closed = true;
    _posts.clear();
    _windows.clear();
    _ownershipEdges.clear();
  }

  bool _accept(int nowUs) {
    if (!observing) return false;
    if ((_lastEvent != null && _lastEvent! > nowUs) ||
        sessionId.isEmpty ||
        !const {'android', 'ios'}.contains(platform)) {
      dispose();
      return false;
    }
    _lastEvent = nowUs;
    return true;
  }

  void post(int nowUs, int frameNumber) {
    if (!_accept(nowUs)) return;
    // iOS callbacks may legitimately skip numbers. Never infer missing frames
    // or manufacture durations from the distance between two IDs.
    if (frameNumber < 0 ||
        (_lastPost != null && _lastPost! >= frameNumber) ||
        _posts.length >= 256) {
      return dispose();
    }
    _lastPost = frameNumber;
    _posts.addLast(frameNumber);
  }

  /// Require one complete frame after the screen settles. Newer posts
  /// can remain queued. They still have to match in order before the
  /// trailing frame can release a period. Never discard queued work.
  int? confirmedAfter(int settledUs, int cutUs) {
    final f = _last;
    if (!observing ||
        f == null ||
        !_usableClock(f) ||
        lower(f) <= settledUs ||
        upper(f) >= cutUs ||
        _lastEvent! >= cutUs) {
      return null;
    }
    return f.id;
  }

  /// Start after the first matched timing. Installing partway through a visit
  /// cannot establish coverage from the beginning.
  void start(int nowUs, String view) {
    if (!_accept(nowUs)) return;
    if (_windows.isNotEmpty ||
        view.isEmpty ||
        _last == null ||
        !_usableClock(_last!) ||
        upper(_last!) >= nowUs) {
      return dispose();
    }
    _ownershipEdges.add(nowUs);
    _windows.add(_Window(view, nowUs, capture?.call()));
  }

  // A public top-route notification can precede the outgoing route's
  // last composite. Never seal an interval that contained an uncertain owner.
  void withholdOpen() {
    if (observing && _windows.isNotEmpty) _windows.last.invalid = true;
  }

  /// Freeze the end timestamp now. Metadata belongs to the interval start.
  void cut(int nowUs, DateTime utcEnd) {
    if (!_accept(nowUs) || _windows.isEmpty) return;
    final current = _windows.last;
    if (nowUs <= current.startUs || upper(_last!) >= nowUs || !utcEnd.isUtc) {
      return dispose();
    }
    // No posted work and no frames: this timer tick cannot ever yield a
    // report. An idle screen must not fill the queue or emit a healthy zero.
    if (current.total == 0 && _posts.isEmpty) {
      _windows.removeLast();
      _windows.add(_Window(current.view, nowUs, capture?.call()));
      return;
    }
    if (_windows.length >= 4) return dispose();
    final key = nextId();
    if (key.isEmpty) return dispose();
    current.seal(nowUs, utcEnd, key);
    _windows.add(_Window(current.view, nowUs, capture?.call()));
  }

  /// A route change on the same observed Flutter surface. Drop the open
  /// tail. Previously cut periods still require a later matching observation.
  void navigate(int nowUs, String nextView) {
    if (!_accept(nowUs) || _windows.isEmpty) return;
    if (nextView.isEmpty ||
        upper(_last!) >= nowUs ||
        _ownershipEdges.length >= 32) {
      return dispose();
    }
    _ownershipEdges.add(nowUs);
    _windows.removeLast();
    _windows.add(_Window(nextView, nowUs, capture?.call()));
  }

  /// Validate the entire callback before releasing any sealed window.
  List<FrameReport> timings(int nowUs, Iterable<Timing> batch) {
    if (!_accept(nowUs)) return const [];
    if (batch.isEmpty) {
      dispose();
      return const [];
    }
    var gap = false;
    for (final frame in batch) {
      final previous = _last;
      // IDs need not be consecutive. A later ID must itself match a post,
      // and the entire remaining batch must still validate before restarting.
      while (_posts.isNotEmpty && _posts.first < frame.id) {
        _posts.removeFirst();
        gap = true;
      }
      if (_posts.isEmpty ||
          _posts.removeFirst() != frame.id ||
          (frame.spanUs <= 0 && platform != 'ios') ||
          lower(frame) < 0 ||
          frame.buildUs > frame.builtUs ||
          frame.builtUs > frame.rasterUs ||
          frame.rasterUs > frame.endUs ||
          upper(frame) > nowUs ||
          frame.endUs - frame.startUs != frame.spanUs ||
          (previous != null &&
              (frame.startUs < previous.startUs ||
                  frame.buildUs < previous.buildUs ||
                  frame.rasterUs < previous.rasterUs ||
                  frame.endUs < previous.endUs))) {
        dispose();
        return const [];
      }
      _last = frame;
      if (gap) continue;
      // iOS may deliver a completed raster before its predicted vsync.
      // With a complete ordered phase chain, isolate any uncertain duration
      // to every period the bracket touches. Never use it to prove coverage.
      if (!_usableClock(frame)) {
        for (final window in _windows) {
          if (upper(frame) >= window.startUs &&
              (window.endUs == null || lower(frame) < window.endUs!)) {
            window.invalid = true;
          }
        }
        continue;
      }
      while (_ownershipEdges.isNotEmpty &&
          _ownershipEdges.first <= lower(frame)) {
        _ownershipEdges.removeFirst();
      }
      final crossedOwner =
          _ownershipEdges.isNotEmpty && _ownershipEdges.first <= frame.endUs;
      for (final window in _windows) {
        if (crossedOwner) {
          if (frame.spanUs > 16000 &&
              frame.endUs >= window.startUs &&
              (window.endUs == null || lower(frame) < window.endUs!)) {
            window.invalid = true;
          }
        } else if (window.startUs <= frame.endUs &&
            (window.endUs == null || frame.endUs < window.endUs!)) {
          window.include(frame.spanUs);
        }
      }
    }
    if (gap) {
      _missedTimings = true;
      dispose();
      return const [];
    }
    final ready = <FrameReport>[];
    // A guard that started past the boundary also rules out a later ordered
    // frame spanning that boundary. A timer by itself never confirms a cut.
    while (_windows.length > 1 &&
        _usableClock(_last!) &&
        _windows.first.endUs! <= lower(_last!)) {
      final item = _windows.removeFirst();
      if (item.total > 0 &&
          !item.invalid &&
          item.matches(sessionId, platform)) {
        ready.add(item.report(sessionId, platform));
      }
    }
    return ready;
  }
}

String _seconds(int micros) {
  if (micros % 1000000 == 0) return (micros ~/ 1000000).toString();
  final fraction = (micros % 1000000).toString().padLeft(6, '0');
  return '${micros ~/ 1000000}.$fraction';
}

class _Window {
  _Window(this.view, this.startUs, this.capture);

  final String view;
  final int startUs;
  final FrameContext? capture;
  int? endUs;
  late final String _timestamp;
  late final String _id;
  final _slow = _Band();
  final _frozen = _Band();
  int total = 0;
  bool invalid = false;

  static final _sessionFormat = RegExp(r'^[a-zA-Z0-9_.@:-]{1,128}$');
  // Match the receiver's Unicode case folding, including long s.
  static final _deviceOsKey = RegExp(
    r'^device_os$',
    caseSensitive: false,
    unicode: true,
  );

  // Check the snapshot, not the live screen: a batch can arrive after a pop.
  bool matches(String sessionId, String platform) {
    final meta = capture?.meta;
    if (meta == null) return true; // Bare probes have no SDK identity.
    final os = meta.os?.name;
    final expectedPlatform = switch (os) {
      'Android' => 'android',
      'iOS' || 'iPadOS' => 'ios',
      _ => null,
    };
    final attributes = meta.session?.attributes;
    return meta.sdk?.name == 'faro-mobile-flutter' &&
        expectedPlatform == platform &&
        _sessionFormat.hasMatch(sessionId) &&
        meta.session?.id == sessionId &&
        view.trim().isNotEmpty &&
        meta.view?.name == view &&
        (attributes == null ||
            attributes.entries.every(
              (a) =>
                  !_deviceOsKey.hasMatch(a.key) ||
                  (a.key == 'device_os' && a.value == os),
            ));
  }

  void seal(int nowUs, DateTime end, String id) {
    endUs = nowUs;
    _timestamp = end.toIso8601String();
    _id = id;
  }

  void include(int micros) {
    total++;
    if (micros > 700000) {
      _frozen.include(micros);
    } else if (micros > 16000) {
      _slow.include(micros);
    }
  }

  FrameReport report(String sessionId, String platform) {
    Event event(_Band band, {required bool frozen}) => Event(
      band.count == 0 ? 'faro.jank.coverage' : 'app.jank',
      attributes: {
        'app.jank.threshold': frozen ? '0.700' : '0.016',
        if (!frozen) 'faro.jank.threshold_max': '0.700',
        'faro.jank.timing_source': 'flutter.$platform.frame_timing.total_span',
        'faro.jank.window_id': _id,
        'faro.jank.total_frames': total.toString(),
        'app.jank.period': _seconds(endUs! - startUs),
        'app.jank.frame_count': band.count.toString(),
        'faro.jank.delay': _seconds(band.delay),
        if (band.count > 0) 'faro.jank.max_duration': _seconds(band.max),
      },
    )..timestamp = _timestamp;
    final payload = Payload(
      capture?.meta ?? Meta(session: Session(sessionId), view: ViewMeta(view)),
    )..events = [event(_slow, frozen: false), event(_frozen, frozen: true)];
    // A null argument to flush would borrow the open batch's later readings.
    return (
      payload: payload,
      device: capture?.device ?? const DynamicDeviceStateCapture(null),
    );
  }
}

class _Band {
  int count = 0;
  int delay = 0;
  int max = 0;
  void include(int micros) {
    count++;
    delay += micros - 16000;
    if (micros > max) max = micros;
  }
}
