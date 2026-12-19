import 'package:flutter/foundation.dart';

import 'security_redaction.dart';

/// Logs a cache failure with its redacted error and stack. developer.log is
/// dropped in release builds, so cache failures go through debugPrint, which
/// release builds keep.
void logCacheFailure(String message, {Object? error, StackTrace? stackTrace}) {
  final line = StringBuffer(message);
  if (error != null) line.write(': ${redactDiagnostic(error)}');
  if (stackTrace != null) line.write('\n${redactDiagnostic(stackTrace)}');
  debugPrint(line.toString());
}
