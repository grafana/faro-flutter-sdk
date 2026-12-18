import 'package:faro/src/integrations/exception_reporting.dart';
import 'package:faro/src/models/exception.dart';
import 'package:flutter/foundation.dart';

class FlutterErrorIntegration {
  FlutterExceptionHandler? _defaultOnError;

  FlutterExceptionHandler? _onErrorIntegration;

  void call() {
    _defaultOnError = FlutterError.onError;
    _onErrorIntegration = (details) async {
      reportException(
        type: details.exception.runtimeType.toString(),
        value: details.exceptionAsString(),
        category: FaroExceptionCategory.unhandledError,
        stacktrace: details.stack,
      );

      if (_defaultOnError != null) {
        _defaultOnError?.call(details);
      }
    };
    FlutterError.onError = _onErrorIntegration;
  }

  void close() {
    FlutterError.onError = _defaultOnError;
  }
}
