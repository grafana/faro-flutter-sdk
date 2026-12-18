// ignore_for_file: lines_longer_than_80_chars

import 'dart:convert';
import 'dart:core';
import 'dart:developer';

import 'package:faro/src/models/user_action_context.dart';

class StackFrames {
  StackFrames(this.filename, this.function, this.lineno, this.colno);
  StackFrames.fromJson(dynamic json) {
    colno = json['colno'];
    lineno = json['lineno'];
    filename = json['filename'];
    function = json['function'];
  }
  int colno = 0;
  int lineno = 0;
  String filename = '';
  String function = '';
  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};

    map['colno'] = colno;
    map['lineno'] = lineno;
    map['filename'] = filename;
    map['function'] = function;
    return map;
  }
}

/// What happened to the app when an exception was reported.
///
/// Consumers read the category, not the exception `type`, to tell a crash from
/// a hang or an error.
enum FaroExceptionCategory {
  /// An unhandled exception or signal ended the process. Reported on the next
  /// launch.
  crash('crash'),

  /// The main thread did not respond.
  hang('hang'),

  /// The OS ended the app for a resource reason while the app was in use.
  osKill('os_kill'),

  /// App code caught the error and reported it, for example with
  /// `Faro().pushError`.
  handledError('handled_error'),

  /// The error reached a global handler and the process survived.
  unhandledError('unhandled_error');

  const FaroExceptionCategory(this.value);

  /// The value sent in the payload.
  final String value;

  /// Returns the category for a payload [value], or null when it is unknown.
  static FaroExceptionCategory? fromValue(Object? value) {
    for (final category in values) {
      if (category.value == value) {
        return category;
      }
    }
    return null;
  }
}

class FaroException {
  /// Create a FaroException with specified type, value, and optional stacktrace and context
  FaroException(
    this.type,
    this.value,
    this.stacktrace, {
    this.context,
    this.trace,
    this.category = FaroExceptionCategory.handledError,
    @Deprecated('Use category. The SDK no longer sends fatal.')
    this.fatal = false,
  });

  FaroException.fromJson(dynamic json) {
    type = json['type'];
    value = json['value'];
    timestamp = json['timestamp'];
    trace = json['trace'];
    category = FaroExceptionCategory.fromValue(json['category']);
    // A payload stored by an older SDK has no category. Keep its fatal flag so
    // the receiver can still classify it when the payload is sent again.
    fatal = json['fatal'] == true;

    // Safely handle stacktrace - maintain as Map<String, dynamic>
    if (json['stacktrace'] != null && json['stacktrace'] is Map) {
      final Map<String, dynamic> rawStacktrace = json['stacktrace'];
      final parsedStacktrace = <String, dynamic>{};
      rawStacktrace.forEach((key, value) {
        parsedStacktrace[key] = value?.toString() ?? '';
      });
      stacktrace = parsedStacktrace;
    } else {
      stacktrace = null;
    }

    // Safely handle context to ensure it's Map<String, String>
    if (json['context'] != null && json['context'] is Map) {
      final Map<String, dynamic> rawContext = json['context'];
      final parsedContext = <String, String>{};
      rawContext.forEach((key, value) {
        parsedContext[key] = value?.toString() ?? '';
      });
      context = parsedContext;
    } else {
      context = null;
    }

    if (json['action'] != null) {
      action = UserActionContext.fromJson(json['action']);
    }
  }

  /// Creates a FaroException from JSON, but returns null if required fields are missing
  /// or if there's a type mismatch in critical fields
  static FaroException? fromJsonOrNull(dynamic json) {
    // Check if required fields exist and build a list of missing fields
    final missingFields = <String>[];
    if (json['type'] == null) {
      missingFields.add('type');
    }
    if (json['value'] == null) {
      missingFields.add('value');
    }
    if (json['timestamp'] == null) {
      missingFields.add('timestamp');
    }
    if (missingFields.isNotEmpty) {
      log(
        'Dropping exception with missing required fields: ${missingFields.join(', ')}',
      );
      return null;
    }

    try {
      return FaroException.fromJson(json);
    } catch (e) {
      log('Error parsing FaroException from JSON: $e');
      return null;
    }
  }

  String type = '';
  String value = '';
  Map<String, dynamic>? stacktrace;
  Map<String, dynamic>? trace;
  Map<String, String>? context;
  FaroExceptionCategory? category;

  /// Only set when read from a payload that an older SDK stored.
  @Deprecated('Use category. The SDK no longer sends fatal.')
  bool fatal = false;
  UserActionContext? action;
  String timestamp = DateTime.now().toUtc().toIso8601String();

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};

    map['type'] = type;
    map['value'] = value;
    map['timestamp'] = timestamp;
    if (category != null) {
      map['category'] = category!.value;
      // ignore: deprecated_member_use_from_same_package
    } else if (fatal) {
      map['fatal'] = true;
    }
    if (stacktrace != null) {
      map['stacktrace'] = stacktrace;
    }
    if (context != null) {
      map['context'] = context;
    }
    if (trace != null && trace!.isNotEmpty) {
      map['trace'] = trace;
    }
    if (action != null) {
      map['action'] = action!.toJson();
    }
    return map;
  }

  static List<Map<String, dynamic>> stackTraceParse(StackTrace stacktrace) {
    const ls = LineSplitter();
    final stackFrames = ls.convert(stacktrace.toString());
    final parsedStackFrames = <Map<String, dynamic>>[];
    for (final stackFrame in stackFrames) {
      if (stackFrame.trim().isEmpty) {
        continue;
      }
      parsedStackFrames.add(_parseStackFrameLine(stackFrame).toJson());
    }
    return parsedStackFrames;
  }

  /// Parses a single stack trace line into a [StackFrames] entry.
  ///
  /// Lines matching the expected Dart VM format (a source location such as
  /// `package:my_app/my_file.dart:10:5` as the last token) are parsed into
  /// structured frames. Any other line is preserved as-is in the `function`
  /// field so that no stack trace information is silently dropped
  /// (see issue #102).
  static StackFrames _parseStackFrameLine(String stackFrame) {
    const pattern =
        '.*((?<module>[a-zA-Z]*):(?<filename>[a-zA-Z-_/.]*):(?<lineno>[0-9]*):(?<colno>[0-9]*)).*';
    final regExp = RegExp(pattern);
    final sf = stackFrame.split(' ');
    final regExpMatch = regExp.firstMatch(sf[sf.length - 1]);
    final lineno = int.tryParse(regExpMatch?.namedGroup('lineno') ?? '');
    final colno = int.tryParse(regExpMatch?.namedGroup('colno') ?? '');
    if (regExpMatch == null ||
        sf.length < 2 ||
        lineno == null ||
        colno == null) {
      // The line does not match the expected format. Preserve the raw line
      // instead of dropping the information.
      return StackFrames('', stackFrame.trim(), 0, 0);
    }
    final filename =
        "${regExpMatch.namedGroup("module")}:${regExpMatch.namedGroup("filename")}";
    return StackFrames(filename, sf[sf.length - 2], lineno, colno);
  }
}
