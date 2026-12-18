import 'package:faro/src/integrations/exception_reporting.dart';
import 'package:faro/src/models/exception.dart';

class RunZonedIntegration {
  static void runZonedOnError(Object exception, StackTrace stackTrace) {
    reportException(
      type: exception.runtimeType.toString(),
      value: exception.toString(),
      category: FaroExceptionCategory.unhandledError,
      stacktrace: stackTrace,
    );
  }
}
