import 'dart:async';
import 'dart:convert';
import 'dart:developer';

import 'package:faro/src/faro.dart';
import 'package:faro/src/offline_transport/collector_outbox.dart';
import 'package:faro/src/transport/delivery_result.dart';
import 'package:faro/src/transport/faro_base_transport.dart';
import 'package:faro/src/transport/task_buffer.dart';
import 'package:http/http.dart' as http;

/// Resolves the current session id to send in the `x-faro-session-id` header.
typedef SessionIdResolver = String Function();

/// Called when the receiver reports that a submitted session is invalid.
typedef SessionInvalidatedHandler = void Function(String sessionId);

class FaroTransport extends BaseTransport {
  FaroTransport({
    required this.collectorUrl,
    required this.apiKey,
    required SessionIdResolver sessionIdResolver,
    int? maxBufferLimit,
    this.headers,
    http.Client? httpClient,
  }) : _sessionIdResolver = sessionIdResolver,
       _httpClient = httpClient {
    _taskBuffer = TaskBuffer(maxBufferLimit ?? 30);
  }

  static const _accepted = 202;
  static const _sessionIdHeader = 'x-faro-session-id';
  static const _sessionStatusHeader = 'x-faro-session-status';
  static const _invalidSessionStatus = 'invalid';

  final String collectorUrl;
  final String apiKey;

  /// Resolves the current session id at send time.
  ///
  /// The `x-faro-session-id` header identifies the session the client
  /// currently considers active — the receiver uses it for server-side
  /// session validation and accounting, independently of the session id
  /// carried in the payload body. Resolving it live keeps the header on the
  /// active session even when a rotation happened after this transport was
  /// created, or when an older cached payload is replayed offline.
  final SessionIdResolver _sessionIdResolver;
  SessionInvalidatedHandler? _onSessionInvalidated;
  TaskBuffer<dynamic>? _taskBuffer;
  final Map<String, String>? headers;

  /// Optional HTTP client seam for tests. When null, the top-level
  /// [http.post] is used, or a per-request client when a timeout applies.
  final http.Client? _httpClient;

  /// Connects receiver invalidation responses to the SDK session manager.
  set sessionInvalidatedHandler(SessionInvalidatedHandler handler) {
    _onSessionInvalidated = handler;
  }

  /// Sends a batch to the collector.
  ///
  /// When offline storage is enabled for this collector, the batch is saved
  /// first and delivered by the outbox. If it cannot be saved, it gets one
  /// direct attempt, unless the collector is currently throttling.
  @override
  Future<void> send(Map<String, dynamic> payloadJson) async {
    final outbox = collectorOutboxOf(this);
    if (outbox == null) {
      await _send(payloadJson, processSessionInvalidation: true);
      return;
    }
    final handoff = await outbox.send(payloadJson);
    if (handoff != OutboxHandoff.notSaved) return;
    if (outbox.isThrottled) {
      log('Faro: Batch not saved while the collector is throttling.');
      return;
    }
    // Nothing is on disk, so this direct attempt cannot cause a duplicate.
    await _send(
      payloadJson,
      processSessionInvalidation: !CollectorOutbox.isHistorical(payloadJson),
    );
  }

  /// Sends historical telemetry without applying receiver session
  /// invalidation to the live session.
  Future<void> sendHistorical(Map<String, dynamic> payloadJson) async {
    await _send(payloadJson, processSessionInvalidation: false);
  }

  /// Sends historical telemetry and reports whether the collector accepted it.
  ///
  /// This is used when the caller owns the only durable copy and must not
  /// discard it until the collector returns a successful response.
  Future<bool> sendHistoricalAcknowledged(Map<String, dynamic> payloadJson) {
    return _send(
      payloadJson,
      processSessionInvalidation: false,
    ).then((result) => result.accepted);
  }

  /// Sends a payload and retains the HTTP outcome for persistent delivery.
  ///
  /// Meant for Faro's offline outbox, not for apps: [DeliveryResult] is not
  /// part of the public API and may change without notice.
  ///
  /// Historical retries must not invalidate the live session. [timeout] bounds
  /// an attempt; a timed-out request may still have reached the collector.
  Future<DeliveryResult> sendWithResult(
    Map<String, dynamic> payloadJson, {
    bool historical = false,
    Duration? timeout,
  }) {
    return _send(
      payloadJson,
      processSessionInvalidation: !historical,
      timeout: timeout,
    );
  }

  Future<DeliveryResult> _send(
    Map<String, dynamic> payloadJson, {
    required bool processSessionInvalidation,
    Duration? timeout,
  }) async {
    if (Faro().enableDataCollection == false) {
      log('Data collection is disabled. Skipping sending data.');
      return const DeliveryResult(DeliveryStatus.notAttempted);
    }

    final String encodedPayload;
    try {
      encodedPayload = jsonEncode(payloadJson);
    } catch (error) {
      log('Faro: Invalid payload (${error.runtimeType}).');
      return const DeliveryResult(DeliveryStatus.permanentFailure);
    }
    try {
      final headers = {
        'Content-Type': 'application/json',
        'x-api-key': apiKey,
        _sessionIdHeader: _sessionIdResolver(),
        ...?this.headers,
      };
      // Capture the effective request value before awaiting the response.
      // Custom headers may override the resolver value using different casing.
      final sentSessionId = _headerValue(headers, _sessionIdHeader);

      var attempted = false;
      final response = await _taskBuffer?.add(() {
        attempted = true;
        return _post(
          Uri.parse(collectorUrl),
          headers: headers,
          body: encodedPayload,
          timeout: timeout,
        );
      });

      if (response != null && response.statusCode ~/ 100 != 2) {
        log('Error sending payload: HTTP ${response.statusCode}.');
        return DeliveryResult.fromResponse(
          response.statusCode,
          _headerValue(response.headers, 'retry-after'),
        );
      }

      if (response == null) {
        return DeliveryResult(
          attempted
              ? DeliveryStatus.retryableFailure
              : DeliveryStatus.notAttempted,
        );
      }

      if (response != null &&
          processSessionInvalidation &&
          sentSessionId != null &&
          response.statusCode == _accepted &&
          _headerValue(response.headers, _sessionStatusHeader) ==
              _invalidSessionStatus) {
        log('Faro: Receiver reported the submitted session as invalid.');
        _onSessionInvalidated?.call(sentSessionId);
      }
      return DeliveryResult(
        DeliveryStatus.accepted,
        statusCode: response.statusCode,
      );
    } catch (error) {
      log('Error sending payload (${error.runtimeType}).');
      return const DeliveryResult(DeliveryStatus.retryableFailure);
    }
  }

  /// Posts [body] to [url].
  ///
  /// `Future.timeout` stops waiting but does not cancel the request, and the
  /// top-level [http.post] closes its client only when the response arrives.
  /// So a request with a [timeout] gets its own client, closed when the
  /// attempt ends, which also drops the connection of a timed-out request.
  /// An injected client is owned by the caller and is never closed here.
  Future<http.Response> _post(
    Uri url, {
    required Map<String, String> headers,
    required String body,
    Duration? timeout,
  }) {
    final injected = _httpClient;
    if (injected != null) {
      final request = injected.post(url, headers: headers, body: body);
      return timeout == null ? request : request.timeout(timeout);
    }
    if (timeout == null) {
      return http.post(url, headers: headers, body: body);
    }
    final client = http.Client();
    return client
        .post(url, headers: headers, body: body)
        .timeout(timeout)
        .whenComplete(client.close);
  }

  static String? _headerValue(Map<String, String> headers, String name) {
    String? value;
    // Custom headers are merged last, so the last case-insensitive match is
    // the effective value sent by the HTTP client.
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == name) {
        value = entry.value;
      }
    }
    return value;
  }
}
