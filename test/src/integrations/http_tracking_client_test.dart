import 'dart:async';
import 'dart:io';

import 'package:faro/src/core/pod.dart';
import 'package:faro/src/faro.dart';
import 'package:faro/src/integrations/http_tracking_client.dart';
import 'package:faro/src/integrations/http_tracking_filter.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/tracing/faro_tracer.dart';
import 'package:faro/src/tracing/span.dart';
import 'package:faro/src/user_actions/telemetry_router.dart';
import 'package:faro/src/user_actions/user_action_types.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class MockHttpClient extends Mock implements HttpClient {}

class MockHttpClientRequest extends Mock implements HttpClientRequest {}

class MockHttpClientResponse extends Mock implements HttpClientResponse {}

class MockHttpHeaders extends Mock implements HttpHeaders {}

class MockSpan extends Mock implements Span {}

/// Captures telemetry handed to the router so tests can inspect the trace
/// context attached to signals pushed by the HTTP integration.
class _RecordingRouter implements TelemetryRouter {
  final List<TelemetryItem> ingested = [];

  @override
  void ingest(
    TelemetryItem item, {
    required SessionActivityKind activity,
    bool skipBuffer = false,
  }) {
    ingested.add(item);
  }
}

void main() {
  group('FaroHttpTrackingClient:', () {
    late MockHttpClient mockHttpClient;
    late HttpTrackingFilter trackingFilter;
    late FaroHttpTrackingClient client;
    late MockHttpClientRequest mockHttpClientRequest;
    late MockHttpHeaders mockRequestHeaders;

    setUp(() {
      mockHttpClient = MockHttpClient();
      trackingFilter = HttpTrackingFilter();
      mockHttpClientRequest = MockHttpClientRequest();
      mockRequestHeaders = MockHttpHeaders();

      when(() => mockHttpClientRequest.method).thenReturn('GET');
      when(() => mockHttpClientRequest.headers).thenReturn(mockRequestHeaders);
      when(
        () => mockHttpClientRequest.uri,
      ).thenReturn(Uri.parse('http://example.com/path'));
      when(() => mockRequestHeaders.add(any(), any())).thenReturn(null);

      client = FaroHttpTrackingClient(
        mockHttpClient,
        trackingFilter: trackingFilter,
        startHttpSpan: pod.resolve(faroHttpTracerProvider).startSpanManual,
      );
    });

    test('should bypass tracking when filter rejects URL', () async {
      client = FaroHttpTrackingClient(
        mockHttpClient,
        trackingFilter: trackingFilter,
        startHttpSpan: (name, {required attributes}) =>
            throw StateError('Filtered requests must not start spans'),
      );
      trackingFilter.configure(
        collectorUrl: 'http://example.com/path',
        ignoreUrls: null,
      );

      final url = Uri.parse('http://example.com/path');
      when(
        () => mockHttpClient.openUrl('GET', url),
      ).thenAnswer((_) async => mockHttpClientRequest);

      final request = await client.openUrl('GET', url);

      expect(request, same(mockHttpClientRequest));
      verify(() => mockHttpClient.openUrl('GET', url)).called(1);
    });

    test('should wrap request when tracked', () async {
      trackingFilter.configure(collectorUrl: null, ignoreUrls: null);

      final url = Uri.parse('http://example.com/path');
      when(
        () => mockHttpClient.openUrl('GET', url),
      ).thenAnswer((_) async => mockHttpClientRequest);

      final request = await client.openUrl('GET', url);
      await Future<void>.delayed(Duration.zero);

      expect(request, isA<FaroTrackingHttpClientRequest>());
    });

    test('should rethrow when opening tracked request throws', () async {
      trackingFilter.configure(collectorUrl: null, ignoreUrls: null);

      final url = Uri.parse('http://example.com/path');
      when(
        () => mockHttpClient.openUrl('GET', url),
      ).thenThrow(const SocketException('boom'));

      await expectLater(
        () => client.openUrl('GET', url),
        throwsA(isA<SocketException>()),
      );
    });

    // Regression guard for https://github.com/grafana/faro-flutter-sdk/issues/75:
    // request telemetry comes from the span (`faro.tracing.fetch`), not from
    // a separate per-request `http_request` event.
    test('completed request does not emit legacy http_request event', () async {
      final router = _RecordingRouter();
      pod.overrideProvider<TelemetryRouter>(
        telemetryRouterProvider,
        (_) => router,
      );
      addTearDown(() => pod.removeOverride(telemetryRouterProvider));
      trackingFilter.configure(collectorUrl: null, ignoreUrls: null);

      final url = Uri.parse('http://example.com/path');
      final mockResponse = MockHttpClientResponse();
      final mockResponseHeaders = MockHttpHeaders();
      when(
        () => mockHttpClient.openUrl('GET', url),
      ).thenAnswer((_) async => mockHttpClientRequest);
      when(() => mockHttpClientRequest.contentLength).thenReturn(0);
      when(mockHttpClientRequest.close).thenAnswer((_) async => mockResponse);
      when(() => mockResponse.statusCode).thenReturn(200);
      when(() => mockResponse.headers).thenReturn(mockResponseHeaders);
      when(() => mockResponseHeaders.contentLength).thenReturn(0);
      when(() => mockResponseHeaders.contentType).thenReturn(null);
      when(
        () => mockResponse.listen(
          any(),
          onError: any(named: 'onError'),
          onDone: any(named: 'onDone'),
          cancelOnError: any(named: 'cancelOnError'),
        ),
      ).thenAnswer((invocation) {
        return const Stream<List<int>>.empty().listen(
          invocation.positionalArguments[0] as void Function(List<int>)?,
          onError: invocation.namedArguments[#onError] as Function?,
          onDone: invocation.namedArguments[#onDone] as void Function()?,
          cancelOnError: invocation.namedArguments[#cancelOnError] as bool?,
        );
      });

      final request = await client.openUrl('GET', url);
      final response = await request.close();
      await response.drain<void>();

      final eventNames = router.ingested
          .map((item) => item.asEvent?.name)
          .nonNulls;
      expect(eventNames, isNot(contains('http_request')));
      expect(Faro().eventMark, isEmpty);
    });
  });

  group('FaroTrackingHttpClientRequest:', () {
    late MockHttpClientRequest mockHttpClientRequest;
    late MockHttpClientResponse mockHttpClientResponse;
    late MockHttpHeaders mockRequestHeaders;
    late MockHttpHeaders mockResponseHeaders;
    late FaroTrackingHttpClientRequest trackedRequest;
    late MockSpan mockSpan;

    setUp(() {
      mockHttpClientRequest = MockHttpClientRequest();
      mockHttpClientResponse = MockHttpClientResponse();
      mockRequestHeaders = MockHttpHeaders();
      mockResponseHeaders = MockHttpHeaders();
      mockSpan = MockSpan();
      when(() => mockSpan.status).thenReturn(SpanStatusCode.unset);

      when(() => mockSpan.traceId).thenReturn('trace-id');
      when(() => mockSpan.spanId).thenReturn('span-id');
      when(() => mockSpan.traceparent).thenReturn('00-trace-id-span-id-01');
      when(() => mockHttpClientRequest.method).thenReturn('GET');
      when(
        () => mockHttpClientRequest.uri,
      ).thenReturn(Uri.parse('http://example.com/path'));
      when(() => mockHttpClientRequest.contentLength).thenReturn(42);
      when(() => mockHttpClientRequest.headers).thenReturn(mockRequestHeaders);

      trackedRequest = FaroTrackingHttpClientRequest(
        mockHttpClientRequest,
        httpSpan: mockSpan,
      );
    });

    test('close should end span on success when response completes', () async {
      when(
        () => mockHttpClientRequest.close(),
      ).thenAnswer((_) async => mockHttpClientResponse);
      when(() => mockHttpClientResponse.statusCode).thenReturn(200);
      when(
        () => mockHttpClientResponse.headers,
      ).thenReturn(mockResponseHeaders);
      when(() => mockResponseHeaders.contentLength).thenReturn(128);
      when(() => mockResponseHeaders.contentType).thenReturn(null);
      when(
        () => mockHttpClientResponse.listen(
          any(),
          onError: any(named: 'onError'),
          onDone: any(named: 'onDone'),
          cancelOnError: any(named: 'cancelOnError'),
        ),
      ).thenAnswer((invocation) {
        final onDone = invocation.namedArguments[#onDone] as void Function()?;
        onDone?.call();
        return const Stream<List<int>>.empty().listen(null);
      });

      final response = await trackedRequest.close();
      verifyNever(() => mockSpan.end());
      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));
      response.listen((_) {});
      await Future<void>.delayed(Duration.zero);

      expect(response, isA<HttpClientResponse>());
      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));
      verify(() => mockSpan.end()).called(1);
    });

    test('close should end span on error', () async {
      when(
        () => mockHttpClientRequest.close(),
      ).thenThrow(const SocketException('close failed'));

      await expectLater(trackedRequest.close, throwsA(isA<Exception>()));
      await Future<void>.delayed(Duration.zero);

      verifyNever(
        () => mockSpan.setAttribute('http.response.status_code', any()),
      );
      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verify(() => mockSpan.end()).called(1);
    });

    test('close should mark span error for 4xx/5xx response', () async {
      when(
        () => mockHttpClientRequest.close(),
      ).thenAnswer((_) async => mockHttpClientResponse);
      when(() => mockHttpClientResponse.statusCode).thenReturn(500);
      when(
        () => mockHttpClientResponse.headers,
      ).thenReturn(mockResponseHeaders);
      when(() => mockResponseHeaders.contentLength).thenReturn(128);
      when(() => mockResponseHeaders.contentType).thenReturn(null);
      when(
        () => mockHttpClientResponse.listen(
          any(),
          onError: any(named: 'onError'),
          onDone: any(named: 'onDone'),
          cancelOnError: any(named: 'cancelOnError'),
        ),
      ).thenAnswer((invocation) {
        final onDone = invocation.namedArguments[#onDone] as void Function()?;
        onDone?.call();
        return const Stream<List<int>>.empty().listen(null);
      });

      final response = await trackedRequest.close();
      response.listen((_) {});
      await Future<void>.delayed(Duration.zero);

      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));
      verify(() => mockSpan.end()).called(1);
    });

    test('done should wrap response and end span on completion', () async {
      when(
        () => mockHttpClientRequest.done,
      ).thenAnswer((_) async => mockHttpClientResponse);
      when(() => mockHttpClientResponse.statusCode).thenReturn(200);
      when(
        () => mockHttpClientResponse.headers,
      ).thenReturn(mockResponseHeaders);
      when(() => mockResponseHeaders.contentLength).thenReturn(128);
      when(() => mockResponseHeaders.contentType).thenReturn(null);
      when(
        () => mockHttpClientResponse.listen(
          any(),
          onError: any(named: 'onError'),
          onDone: any(named: 'onDone'),
          cancelOnError: any(named: 'cancelOnError'),
        ),
      ).thenAnswer((invocation) {
        final onDone = invocation.namedArguments[#onDone] as void Function()?;
        onDone?.call();
        return const Stream<List<int>>.empty().listen(null);
      });

      final response = await trackedRequest.done;

      expect(response, isA<FaroTrackingHttpResponse>());
      verifyNever(() => mockSpan.end());
      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));

      response.listen((_) {});
      await Future<void>.delayed(Duration.zero);

      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));
      verify(() => mockSpan.end()).called(1);
    });

    test('abort should finish the span and forward the error', () {
      final error = StateError('aborted');
      final stackTrace = StackTrace.current;

      trackedRequest.abort(error, stackTrace);

      verify(() => mockHttpClientRequest.abort(error, stackTrace)).called(1);
      verifyNever(
        () => mockSpan.setAttribute('http.response.status_code', any()),
      );
      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verify(
        () => mockSpan.recordException(error, stackTrace: stackTrace),
      ).called(1);
      verify(() => mockSpan.end()).called(1);
    });

    test(
      'abort without exception still records an error without a response code',
      () {
        trackedRequest.abort();

        verify(() => mockHttpClientRequest.abort(any(), any())).called(1);
        verifyNever(
          () => mockSpan.setAttribute('http.response.status_code', any()),
        );
        verify(
          () => mockSpan.setStatus(
            SpanStatusCode.error,
            message: any(named: 'message'),
          ),
        ).called(1);
        verify(() => mockSpan.end()).called(1);
      },
    );

    test('addStream failure omits response code and ends the span', () async {
      const stream = Stream<List<int>>.empty();
      when(
        () => mockHttpClientRequest.addStream(stream),
      ).thenThrow(const SocketException('upload failed'));

      await expectLater(
        () => trackedRequest.addStream(stream),
        throwsA(isA<SocketException>()),
      );

      verifyNever(
        () => mockSpan.setAttribute('http.response.status_code', any()),
      );
      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verify(() => mockSpan.end()).called(1);
    });
  });

  group('FaroTrackingHttpResponse subscription handlers:', () {
    late MockHttpClientRequest mockHttpClientRequest;
    late MockHttpClientResponse mockHttpClientResponse;
    late MockHttpHeaders mockRequestHeaders;
    late MockHttpHeaders mockResponseHeaders;
    late FaroTrackingHttpClientRequest trackedRequest;
    late MockSpan mockSpan;
    late StreamController<List<int>> responseStreamController;
    late _RecordingRouter router;

    setUp(() {
      mockHttpClientRequest = MockHttpClientRequest();
      mockHttpClientResponse = MockHttpClientResponse();
      mockRequestHeaders = MockHttpHeaders();
      mockResponseHeaders = MockHttpHeaders();
      mockSpan = MockSpan();
      when(() => mockSpan.status).thenReturn(SpanStatusCode.unset);
      responseStreamController = StreamController<List<int>>();
      router = _RecordingRouter();
      pod.overrideProvider<TelemetryRouter>(
        telemetryRouterProvider,
        (_) => router,
      );

      when(() => mockSpan.traceId).thenReturn('trace-id');
      when(() => mockSpan.spanId).thenReturn('span-id');
      when(() => mockSpan.traceparent).thenReturn('00-trace-id-span-id-01');
      when(() => mockHttpClientRequest.method).thenReturn('GET');
      when(
        () => mockHttpClientRequest.uri,
      ).thenReturn(Uri.parse('http://example.com/path'));
      when(() => mockHttpClientRequest.contentLength).thenReturn(42);
      when(() => mockHttpClientRequest.headers).thenReturn(mockRequestHeaders);
      when(
        () => mockHttpClientRequest.close(),
      ).thenAnswer((_) async => mockHttpClientResponse);
      when(() => mockHttpClientResponse.statusCode).thenReturn(200);
      when(
        () => mockHttpClientResponse.headers,
      ).thenReturn(mockResponseHeaders);
      when(() => mockResponseHeaders.contentLength).thenReturn(128);
      when(() => mockResponseHeaders.contentType).thenReturn(null);
      when(
        () => mockHttpClientResponse.listen(
          any(),
          onError: any(named: 'onError'),
          onDone: any(named: 'onDone'),
          cancelOnError: any(named: 'cancelOnError'),
        ),
      ).thenAnswer((invocation) {
        final onData =
            invocation.positionalArguments[0] as void Function(List<int>)?;
        final onError = invocation.namedArguments[#onError] as Function?;
        final onDone = invocation.namedArguments[#onDone] as void Function()?;
        final cancelOnError =
            invocation.namedArguments[#cancelOnError] as bool?;
        return responseStreamController.stream.listen(
          onData,
          onError: onError,
          onDone: onDone,
          cancelOnError: cancelOnError,
        );
      });

      trackedRequest = FaroTrackingHttpClientRequest(
        mockHttpClientRequest,
        httpSpan: mockSpan,
      );
    });

    tearDown(() {
      if (!responseStreamController.isClosed) {
        responseStreamController.close();
      }
      pod.removeOverride(telemetryRouterProvider);
    });

    test('replacing onDone via setter should still end span', () async {
      final response = await trackedRequest.close();
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {});

      subscription.onDone(() {});

      responseStreamController.close();
      await Future<void>.delayed(Duration.zero);

      verify(() => mockSpan.end()).called(1);
    });

    test('replacing onError via setter should still end span', () async {
      final response = await trackedRequest.close();
      final errors = <Object>[];
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {});

      subscription.onError(errors.add);

      responseStreamController.addError(StateError('boom'), StackTrace.current);
      await Future<void>.delayed(Duration.zero);

      verifyNever(() => mockSpan.setAttribute('http.status_code', 0));
      verifyNever(() => mockSpan.setStatus(SpanStatusCode.ok));
      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verify(() => mockSpan.end()).called(1);
      expect(errors, hasLength(1));
    });

    test(
      'replacing onError with two-arg handler should forward both args',
      () async {
        final response = await trackedRequest.close();
        final errors = <Object>[];
        final traces = <StackTrace>[];
        // ignore: cancel_subscriptions
        final subscription = response.listen((_) {});

        subscription.onError((Object e, StackTrace st) {
          errors.add(e);
          traces.add(st);
        });

        final testTrace = StackTrace.current;
        responseStreamController.addError(StateError('boom'), testTrace);
        await Future<void>.delayed(Duration.zero);

        verify(() => mockSpan.end()).called(1);
        expect(errors, hasLength(1));
        expect(traces, hasLength(1));
      },
    );

    test('replacing onDone with null should still end span', () async {
      final response = await trackedRequest.close();
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {});

      subscription.onDone(null);

      responseStreamController.close();
      await Future<void>.delayed(Duration.zero);

      verify(() => mockSpan.end()).called(1);
    });

    test('replacing onError with null should still end span', () async {
      final response = await trackedRequest.close();
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {}, onError: (Object e) {});

      subscription.onError(null);

      responseStreamController.addError(StateError('boom'), StackTrace.current);
      await Future<void>.delayed(Duration.zero);

      verify(() => mockSpan.end()).called(1);
    });

    test('asFuture should end span when stream completes normally', () async {
      final response = await trackedRequest.close();
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {});

      final future = subscription.asFuture<void>();

      responseStreamController.close();
      await future;

      verify(() => mockSpan.end()).called(1);
    });

    test('asFuture should end span when stream emits error', () async {
      final response = await trackedRequest.close();
      // ignore: cancel_subscriptions
      final subscription = response.listen((_) {});

      final future = subscription.asFuture<void>();

      responseStreamController.addError(StateError('boom'), StackTrace.current);

      await expectLater(future, throwsA(isA<StateError>()));
      verify(
        () => mockSpan.setStatus(
          SpanStatusCode.error,
          message: any(named: 'message'),
        ),
      ).called(1);
      verify(() => mockSpan.end()).called(1);
    });

    test(
      'network_error log redacts the URL and preserves span trace context',
      () async {
        when(() => mockHttpClientRequest.uri).thenReturn(
          Uri.parse(
            'https://alice:example-password@example.com/path?'
            'sig=example-signature&token=example-token'
            '&password=example-password'
            '&api_key=example-key&color=blue',
          ),
        );
        trackedRequest = FaroTrackingHttpClientRequest(
          mockHttpClientRequest,
          httpSpan: mockSpan,
        );
        final response = await trackedRequest.close();
        // An onError with an unsupported signature (neither one- nor two-arg)
        // forces the integration onto its fallback pushLog path.
        // ignore: cancel_subscriptions
        response.listen((_) {}, onError: () {});

        responseStreamController.addError(
          StateError('boom'),
          StackTrace.current,
        );
        await Future<void>.delayed(Duration.zero);

        final logItem = router.ingested.firstWhere(
          (item) => item.type == TelemetryItemType.log,
        );
        expect(
          logItem.asLog!.message,
          'network_error on : GET : '
          'https://REDACTED:REDACTED@example.com/path?'
          'sig=REDACTED&token=REDACTED&password=REDACTED&api_key=REDACTED'
          '&color=blue',
        );
        expect(
          logItem.asLog!.trace,
          equals({'trace_id': 'trace-id', 'span_id': 'span-id'}),
        );
      },
    );
  });
}
