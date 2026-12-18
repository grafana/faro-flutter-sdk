import 'package:faro/src/navigation/frame_visits/flutter_visit_probe.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late VisitProbe probe;
  late int frame;
  late int window;
  final end = DateTime.utc(2026, 6, 1, 12);

  Timing draw(int start, int duration, {int? build}) {
    probe.post(start, ++frame);
    return (
      id: frame,
      startUs: start,
      buildUs: build ?? start,
      builtUs: start,
      rasterUs: start,
      endUs: start + duration,
      spanUs: duration,
    );
  }

  void observe(String platform) {
    frame = 0;
    window = 0;
    probe = VisitProbe(
      sessionId: 'session',
      platform: platform,
      nextId: () => 'id-${++window}',
    );
    probe.timings(2000, [draw(100, 1000)]);
    probe.start(3000, 'Catalog');
  }

  for (final platform in ['android', 'ios']) {
    test('$platform separates thresholds to one microsecond', () {
      observe(platform);
      final batch = [
        draw(4000, 16000),
        draw(21000, 16001),
        draw(40000, 700000),
        draw(741000, 700001),
      ];
      probe.cut(1503000, end);
      expect(probe.timings(1504000, batch), isEmpty);
      final tail = draw(1505000, 200);
      final report = probe.timings(1506000, [tail]).single.payload;
      final slow = report.events.first.attributes!;
      final frozen = report.events.last.attributes!;
      expect(report.events, hasLength(2));
      for (final event in report.events) {
        expect(event.timestamp, end.toIso8601String());
        expect(event.name, 'app.jank');
        final attributes = event.attributes!;
        expect(attributes['app.jank.period'], '1.500000');
        expect(
          attributes['faro.jank.timing_source'],
          'flutter.$platform.frame_timing.total_span',
        );
        expect(attributes['faro.jank.total_frames'], '4');
        expect(attributes['faro.jank.window_id'], 'id-1');
        expect(attributes, isNot(contains('faro.jank.contract_version')));
      }
      expect(slow['app.jank.frame_count'], '2');
      expect(slow['app.jank.threshold'], '0.016');
      expect(slow['faro.jank.threshold_max'], '0.700');
      expect(slow['faro.jank.max_duration'], '0.700000');
      expect(slow['faro.jank.delay'], '0.684001');
      expect(frozen['app.jank.frame_count'], '1');
      expect(frozen['app.jank.threshold'], '0.700');
      expect(frozen, isNot(contains('faro.jank.threshold_max')));
      expect(frozen['faro.jank.max_duration'], '0.700001');
      expect(frozen['faro.jank.delay'], '0.684001');
    });
  }

  test('ordinary cut assigns a spanning frame by end exactly once', () {
    observe('android');
    final before = draw(4000, 1000);
    final crossing = draw(6000, 43000);
    probe.cut(49000, end);
    final first = probe
        .timings(51000, [before, crossing, draw(50000, 500)])
        .single
        .payload
        .events
        .first;
    expect(first.name, 'faro.jank.coverage');
    expect(first.attributes!['faro.jank.total_frames'], '1');
    expect(first.attributes!['faro.jank.delay'], '0');
    expect(first.attributes, isNot(contains('faro.jank.max_duration')));
    probe.cut(52000, end);
    final second = probe
        .timings(54000, [draw(53000, 500)])
        .single
        .payload
        .events
        .first;
    expect(second.name, 'app.jank');
    expect(second.attributes!['faro.jank.total_frames'], '2');
    expect(second.attributes!['app.jank.frame_count'], '1');
    expect(
      second.attributes!['faro.jank.window_id'],
      isNot(first.attributes!['faro.jank.window_id']),
    );
  });

  test('crossing a view vetoes both periods, not the next good one', () {
    observe('android');
    final before = draw(4000, 1000);
    final crossing = draw(6000, 43000);
    probe.cut(23000, end);
    probe.navigate(23000, 'Details');
    expect(probe.timings(51000, [before, crossing, draw(50000, 500)]), isEmpty);
    probe.cut(52000, end);
    expect(probe.timings(54000, [draw(53000, 500)]), isEmpty);
    probe.cut(55000, end);
    final next = probe.timings(57000, [draw(56000, 500)]).single.payload;
    expect(next.meta!.view!.name, 'Details');
    expect(next.events.map((e) => e.attributes!['app.jank.frame_count']), [
      '0',
      '0',
    ]);
  });

  test('idle cuts never accumulate empty windows or publish zeros', () {
    observe('android');
    for (var i = 1; i <= 12; i++) {
      probe.cut(30000000 * i, end);
    }
    expect(probe.observing, isTrue);
    expect(window, 0);
    expect(probe.timings(361000000, [draw(360100000, 836000)]), isEmpty);
    probe.cut(390000000, end);
    final next = probe
        .timings(390002000, [draw(390001000, 200)])
        .single
        .payload;
    expect(next.events.last.attributes!['app.jank.frame_count'], '1');
    expect(next.events.last.attributes!['app.jank.period'], '30');
  });

  test('iOS projected vsync cannot hide an ambiguous slow frame', () {
    observe('ios');
    final possibleSlow = draw(10000, 15000, build: 7000);
    expect(probe.timings(30000, [possibleSlow, draw(26000, 200)]), isEmpty);
    probe.cut(31000, end);
    expect(probe.timings(34000, [draw(32000, 200)]), isEmpty);
    probe.cut(35000, end);
    expect(probe.timings(38000, [draw(36000, 200)]), hasLength(1));
  });
}
