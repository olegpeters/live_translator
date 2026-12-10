import 'dart:collection';

import 'package:flutter/foundation.dart';

enum LogLevel { debug, info, warning, error }

class LogEntry {
  final DateTime timestamp;
  final LogLevel level;
  final String tag;
  final String message;
  final Object? error;
  final StackTrace? stackTrace;

  /// Position in the session log (entries of both buffers are merged by it).
  final int sequence;

  LogEntry({
    this.sequence = 0,
    required this.timestamp,
    required this.level,
    required this.tag,
    required this.message,
    this.error,
    this.stackTrace,
  });

  String get levelString {
    switch (level) {
      case LogLevel.debug:
        return 'DEBUG';
      case LogLevel.info:
        return 'INFO';
      case LogLevel.warning:
        return 'WARN';
      case LogLevel.error:
        return 'ERROR';
    }
  }

  String toFormattedString() {
    final timeStr = _formatTimestamp(timestamp);
    final buffer = StringBuffer('[$timeStr] [$levelString] [$tag] $message');
    if (error != null) {
      buffer.write('\n  Error: $error');
    }
    if (stackTrace != null) {
      buffer.write('\n  StackTrace:\n$stackTrace');
    }
    return buffer.toString();
  }

  static String _formatTimestamp(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    final ms = dt.millisecond.toString().padLeft(3, '0');
    return '$y-$m-$d $hh:$mm:$ss.$ms';
  }
}

/// In-memory session log (shown in the log viewer, attached to bug reports).
///
/// Warnings and errors are kept in their own buffer: in a long session the routine entries
/// roll over, but what went wrong stays available from the start of the session.
class AppLogger {
  static final DateTime sessionStart = DateTime.now();

  /// Routine entries (debug, info) / problems (warning, error) kept; older ones are dropped.
  static const int maxRoutineEntries = 4000;
  static const int maxProblemEntries = 1000;

  static final ListQueue<LogEntry> _routine = ListQueue();
  static final ListQueue<LogEntry> _problems = ListQueue();
  static int _sequence = 0;
  static int _droppedRoutine = 0;
  static int _droppedProblems = 0;

  /// ValueNotifier that emits total entry count whenever logs are added or cleared.
  static final ValueNotifier<int> logCountNotifier = ValueNotifier<int>(0);

  /// Add a log entry to the temporary session log.
  static void log(
    String message, {
    String tag = 'App',
    LogLevel level = LogLevel.info,
    Object? error,
    StackTrace? stackTrace,
  }) {
    final entry = LogEntry(
      sequence: _sequence++,
      timestamp: DateTime.now(),
      level: level,
      tag: tag,
      message: message,
      error: error,
      stackTrace: stackTrace,
    );

    if (level == LogLevel.warning || level == LogLevel.error) {
      _problems.add(entry);
      if (_problems.length > maxProblemEntries) {
        _problems.removeFirst();
        _droppedProblems++;
      }
    } else {
      _routine.add(entry);
      if (_routine.length > maxRoutineEntries) {
        _routine.removeFirst();
        _droppedRoutine++;
      }
    }

    logCountNotifier.value = _routine.length + _problems.length;

    if (kDebugMode) {
      debugPrint(entry.toFormattedString());
    }
  }

  static void info(
    String message, {
    String tag = 'App',
    Object? error,
    StackTrace? stackTrace,
  }) {
    log(
      message,
      tag: tag,
      level: LogLevel.info,
      error: error,
      stackTrace: stackTrace,
    );
  }

  static void warning(
    String message, {
    String tag = 'App',
    Object? error,
    StackTrace? stackTrace,
  }) {
    log(
      message,
      tag: tag,
      level: LogLevel.warning,
      error: error,
      stackTrace: stackTrace,
    );
  }

  static void error(
    String message, {
    String tag = 'App',
    Object? error,
    StackTrace? stackTrace,
  }) {
    log(
      message,
      tag: tag,
      level: LogLevel.error,
      error: error,
      stackTrace: stackTrace,
    );
  }

  static void debug(
    String message, {
    String tag = 'App',
    Object? error,
    StackTrace? stackTrace,
  }) {
    log(
      message,
      tag: tag,
      level: LogLevel.debug,
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// Log entries of this session in chronological order (unmodifiable).
  static List<LogEntry> get logs {
    final merged = <LogEntry>[];
    final a = _routine.iterator, b = _problems.iterator;
    var hasA = a.moveNext(), hasB = b.moveNext();
    while (hasA || hasB) {
      if (hasA && (!hasB || a.current.sequence < b.current.sequence)) {
        merged.add(a.current);
        hasA = a.moveNext();
      } else {
        merged.add(b.current);
        hasB = b.moveNext();
      }
    }
    return List.unmodifiable(merged);
  }

  /// Entries dropped because a buffer was full (routine / warnings and errors).
  static int get droppedRoutineEntries => _droppedRoutine;
  static int get droppedProblemEntries => _droppedProblems;

  /// Clear all stored log entries for this session.
  static void clear() {
    _routine.clear();
    _problems.clear();
    _droppedRoutine = 0;
    _droppedProblems = 0;
    logCountNotifier.value = 0;
  }

  /// Version of the running build (set at start), shown in the export header.
  static String appVersion = '?';

  /// Generate full formatted text string for export.
  static String exportFormattedLog() {
    final now = DateTime.now();
    final entries = logs;
    final buffer = StringBuffer();
    buffer.writeln('==================================================');
    buffer.writeln('Auditorium App Log');
    buffer.writeln('App Version: $appVersion');
    buffer.writeln('App Launch: ${LogEntry._formatTimestamp(sessionStart)}');
    buffer.writeln('Export Time: ${LogEntry._formatTimestamp(now)}');
    buffer.writeln('Total Log Entries: ${entries.length}');
    if (_droppedRoutine > 0 || _droppedProblems > 0) {
      buffer.writeln('Dropped (buffer full): $_droppedRoutine oldest routine entries, '
          '$_droppedProblems oldest warnings/errors');
    }
    buffer.writeln('==================================================\n');

    if (entries.isEmpty) {
      buffer.writeln('(Keine Log-Einträge vorhanden)');
    } else {
      for (final entry in entries) {
        buffer.writeln(entry.toFormattedString());
      }
    }

    return buffer.toString();
  }
}
