import 'package:faro/src/core/pod.dart';
import 'package:faro/src/models/exception.dart';
import 'package:faro/src/session/session_activity_kind.dart';
import 'package:faro/src/tracing/faro_span_context.dart';
import 'package:faro/src/tracing/faro_tracer.dart';
import 'package:faro/src/user_actions/telemetry_router.dart';
import 'package:faro/src/user_actions/user_action_types.dart';

/// Sends an exception with the given [category] through the SDK pipeline.
///
/// `Faro().pushError` and the global error integrations share this path.
void reportException({
  required String type,
  required String value,
  required FaroExceptionCategory category,
  StackTrace? stacktrace,
  Map<String, String>? context,
  FaroSpanContext? spanContext,
}) {
  var parsedStackTrace = <String, dynamic>{};
  if (stacktrace != null) {
    parsedStackTrace = {'frames': FaroException.stackTraceParse(stacktrace)};
  }

  final faroException = FaroException(
    type,
    value,
    parsedStackTrace,
    context: context,
    trace:
        (spanContext ?? pod.resolve(faroTracerProvider).getActiveSpanContext())
            ?.toJson(),
    category: category,
  );
  pod
      .resolve(telemetryRouterProvider)
      .ingest(
        TelemetryItem.fromException(faroException),
        activity: SessionActivityKind.passive,
      );
}
