import 'dart:async';
import 'dart:convert';
import 'dart:developer';
import 'dart:io';

import 'package:uuid/uuid.dart';

Map<String, dynamic> _decodeMap(String contents) {
  final value = jsonDecode(contents);
  if (value is! Map<String, dynamic>) {
    throw const FormatException('Invalid outbox object.');
  }
  return value;
}

DateTime _timestamp(Object? value) {
  if (value is! int || value < -8640000000000000 || value > 8640000000000000) {
    throw const FormatException('Invalid outbox timestamp.');
  }
  return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
}

Map<String, dynamic> _payload(Map<String, dynamic> record) {
  final payload = record['payload'];
  if (payload is! Map<String, dynamic>) {
    throw const FormatException('Invalid outbox payload.');
  }
  return payload;
}

/// A saved batch. Payloads are read only when they are ready to be delivered.
class OutboxEntry {
  /// Describes a committed outbox file.
  const OutboxEntry(this.file, this.timestamp, this.expires, this.bytes);

  /// The committed file, uniquely identifying this batch.
  final File file;

  /// When the batch first entered persistent storage.
  final DateTime timestamp;

  /// When the batch is removed even if it was not delivered.
  final DateTime expires;

  /// The encoded record size, including its envelope.
  final int bytes;

  /// Reads the original payload without rebuilding or changing its metadata.
  Future<Map<String, dynamic>> readPayload() async {
    return _payload(_decodeMap(await file.readAsString()));
  }
}

/// Bounded, serialized storage with one committed file per telemetry batch.
///
/// Engines in one process each have their own store on the same directory.
/// Saving is safe from all of them. Importing, delivering and removing batches
/// needs the outbox lease, and [refresh] picks up what another engine changed.
///
/// A temporary file is flushed before it is renamed into the ready queue.
/// Network operations must happen outside this store's operation lock.
class OutboxStore {
  /// Creates storage in [directory].
  ///
  /// Batches and retry state saved for another [destination] are ignored.
  /// Another engine may still deliver such a batch, so it is only removed once
  /// it expires.
  OutboxStore({
    required this.directory,
    required this.destination,
    required this.maxCount,
    required this.maxBytes,
    required this.maxAge,
    this.legacyFile,
    this.drainOnly = false,
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now {
    if (maxCount <= 0 || maxBytes <= 0 || maxAge <= Duration.zero) {
      throw ArgumentError('Outbox limits must be positive.');
    }
  }

  /// The directory containing this outbox's files.
  final Directory directory;

  /// Identifies the collector batches are saved for, such as a hash of its
  /// URL and API key. Batches saved for another collector are never sent.
  final String destination;

  /// Maximum number of committed batches.
  final int maxCount;

  /// Maximum aggregate encoded size of committed batches.
  final int maxBytes;

  /// Maximum retention age, measured from initial persistence.
  final Duration maxAge;

  /// The previous newline-delimited offline cache, when upgrading. Imported by
  /// [importLegacy].
  final File? legacyFile;

  /// Whether this store belongs to an engine with offline storage off, which
  /// only delivers what is left. Its own limits must not remove what an engine
  /// with offline storage on saved, so batches go by the expiry saved in them.
  final bool drainOnly;

  /// Retry files of other collectors older than this no longer matter, since a
  /// deadline is at most an hour away.
  static const _staleRetryAge = Duration(days: 1);

  /// Temporary files older than this were left by an interrupted write. A
  /// newer one may belong to an engine that is saving right now.
  static const _abandonedWriteAge = Duration(minutes: 10);
  final DateTime Function() _clock;
  final List<OutboxEntry> _entries = [];
  final Map<String, File> _unreadableFiles = {};

  /// Unexpired batches for other collectors, with the time they expire.
  final Map<String, DateTime> _otherCollectors = {};

  /// Handled batches whose file could not be deleted.
  final Set<String> _undeleted = {};
  Future<void> _operations = Future<void>.value();
  bool _initialized = false;

  /// Whether a later drain must retry files that could not be read.
  bool get hasUnreadableFiles => _unreadableFiles.isNotEmpty;

  Future<T> _locked<T>(Future<T> Function() action) {
    final operation = _operations.then((_) => action());
    _operations = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  /// Saves an immutable, already encoded payload before acknowledging handoff.
  ///
  /// Returns null for an oversized batch or one already outside retention.
  /// Throws only when the batch was not committed. A returned entry is on disk
  /// even if evicting older batches failed afterwards; that eviction is
  /// retried by the next store operation.
  Future<OutboxEntry?> enqueue(String payload) => _locked(() async {
    await _initialize();
    await _prune();
    return _append(
      payload,
      _clock(),
      const Uuid().v4(),
      tolerateCleanupFailure: true,
    );
  });

  /// Lists oldest batches first, enforcing retention even without connectivity.
  Future<List<OutboxEntry>> pending() => _locked(() async {
    await _initialize();
    await _prune();
    return List<OutboxEntry>.of(_entries);
  });

  /// Retries failed startup reads once, without rescanning readable batches.
  /// Call once per drain, rather than once per delivered batch.
  Future<void> retryUnreadableFiles() => _locked(() async {
    if (!_initialized) {
      await _initialize();
      return;
    }
    for (final file in List<File>.of(_unreadableFiles.values)) {
      await _recoverFile(file);
    }
    _sort();
    await _prune();
  });

  /// Picks up batches that another engine saved or removed. Batches that are
  /// already known are not read again.
  Future<void> refresh() => _locked(() async {
    if (_initialized) {
      await _scan();
    } else {
      await _initialize();
    }
  });

  /// Imports [legacyFile], if there is one. Call before delivering batches.
  Future<void> importLegacy() => _locked(() async {
    await _initialize();
    await _importLegacy();
  });

  /// Removes a terminal batch.
  ///
  /// The entry leaves the index before its file is deleted, so a failed
  /// deletion cannot make it pending again in this launch. The file is indexed
  /// again on the next start, which replays it at most once.
  Future<void> remove(OutboxEntry entry) => _locked(() async {
    _entries.removeWhere((item) => item.file.uri == entry.file.uri);
    _undeleted.add(entry.file.path);
    await _delete(entry.file);
    _undeleted.remove(entry.file.path);
  });

  /// Deletes retained telemetry, retry state and the legacy cache.
  Future<void> clear() => _locked(() async {
    await directory.create(recursive: true);
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File &&
          (entity.path.endsWith('.json') || entity.path.endsWith('.tmp'))) {
        await _delete(entity);
      }
    }
    final legacy = legacyFile;
    if (legacy != null) await _delete(legacy);
    _entries.clear();
    _unreadableFiles.clear();
    _otherCollectors.clear();
    _initialized = true;
  });

  /// Loads the persisted collector-wide retry deadline and failure count.
  Future<({DateTime? retryAt, int failures})> readRetryState() =>
      _locked(() async {
        await _initialize();
        try {
          final state = _decodeMap(await _retryFile.readAsString());
          if (state['destination'] != destination) {
            // A wait requested by another collector does not apply.
            return (retryAt: null, failures: 0);
          }
          final failures = state['failures'];
          if (failures is! int) {
            throw const FormatException('Invalid retry count.');
          }
          return (retryAt: _timestamp(state['retryAt']), failures: failures);
        } on PathNotFoundException {
          return (retryAt: null, failures: 0);
        } on FormatException {
          return (retryAt: null, failures: 0);
        }
      });

  /// Persists throttling so reconnects and restarts respect server hints.
  Future<void> writeRetryState(DateTime? retryAt, int failures) =>
      _locked(() async {
        await _initialize();
        if (retryAt == null) {
          await _delete(_retryFile);
        } else {
          await _atomicWrite(
            _retryFile,
            jsonEncode({
              'destination': destination,
              'retryAt': retryAt.millisecondsSinceEpoch,
              'failures': failures,
            }),
          );
        }
      });

  /// One file per collector, so engines that use different collectors do not
  /// overwrite each other's deadline.
  File get _retryFile => File('${directory.path}/retry-$destination.json');

  /// Version 0.20.0 had one retry file for all collectors.
  Future<void> _migrateRetryFile() async {
    final previous = File('${directory.path}/retry.json');
    try {
      final state = _decodeMap(await previous.readAsString());
      if (state['destination'] == destination) {
        await previous.rename(_retryFile.path);
      }
    } on FormatException {
      await _delete(previous);
    } on PathNotFoundException {
      // Nothing to migrate, or another engine did it.
    }
  }

  Future<void> _initialize() async {
    if (_initialized) return;
    _entries.clear();
    _unreadableFiles.clear();
    _otherCollectors.clear();
    await _scan();
    await _migrateRetryFile();
    _initialized = true;
  }

  Future<void> _scan() async {
    await directory.create(recursive: true);
    final known = {
      for (final entry in _entries) entry.file.path,
      ..._unreadableFiles.keys,
      ..._otherCollectors.keys,
      ..._undeleted,
    };
    final found = <String>{};
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is! File) continue;
      if (entity.path.endsWith('.tmp')) {
        await _deleteOlderThan(_abandonedWriteAge, entity);
      } else if (entity.path.startsWith('${directory.path}/retry') &&
          entity.path != _retryFile.path) {
        await _deleteOlderThan(_staleRetryAge, entity);
      } else if (entity.path.endsWith('.batch.json')) {
        found.add(entity.path);
        if (!known.contains(entity.path)) await _recoverFile(entity);
      }
    }
    // The store lock keeps saves of this engine out while the scan runs.
    _entries.removeWhere((entry) => !found.contains(entry.file.path));
    _unreadableFiles.removeWhere((path, _) => !found.contains(path));
    _otherCollectors.removeWhere((path, _) => !found.contains(path));
    _sort();
    await _prune();
  }

  Future<void> _deleteOlderThan(Duration limit, File file) async {
    try {
      // ignore: avoid_slow_async_io
      final modified = await file.lastModified();
      final age = DateTime.now().difference(modified);
      if (age > limit) await _delete(file);
    } on FileSystemException {
      // Committed or removed meanwhile, or checked again on the next start.
    }
  }

  Future<void> _recoverFile(File file) async {
    try {
      final size = await file.length();
      final record = _decodeMap(await file.readAsString());
      if (record['version'] != 1 ||
          record['payload'] is! Map<String, dynamic>) {
        throw const FormatException('Invalid outbox record.');
      }
      if (record['destination'] != destination) {
        // Saved by an engine that uses another collector, or before the app
        // changed its collector URL. It must not be delivered to this one.
        _otherCollectors[file.path] = _savedExpiry(record);
      } else if (!drainOnly && size > maxBytes) {
        await _delete(file);
      } else {
        final timestamp = _timestamp(record['timestamp']);
        final expires = drainOnly
            ? _savedExpiry(record)
            : timestamp.add(maxAge);
        _entries.add(OutboxEntry(file, timestamp, expires, size));
      }
      _unreadableFiles.remove(file.path);
    } on PathNotFoundException {
      _unreadableFiles.remove(file.path);
    } on FormatException {
      _unreadableFiles.remove(file.path);
      try {
        await _delete(file);
      } on FileSystemException {
        // Never indexed, so it is not sent. Removal is retried on next start.
        log('Faro: Outbox could not remove an invalid batch.');
      }
    } on FileSystemException {
      // Keep inaccessible files for a later drain without rereading others.
      _unreadableFiles[file.path] = file;
    }
  }

  /// The expiry set by the engine that saved the batch. Version 0.20.0 did not
  /// save one.
  DateTime _savedExpiry(Map<String, dynamic> record) => record['expires'] is int
      ? _timestamp(record['expires'])
      : _timestamp(record['timestamp']).add(maxAge);

  Future<OutboxEntry?> _append(
    String payload,
    DateTime timestamp,
    String id, {
    bool tolerateCleanupFailure = false,
  }) async {
    if (_clock().difference(timestamp) > maxAge) return null;
    final expires = timestamp.add(maxAge);
    final contents =
        '{"version":1,"timestamp":${timestamp.millisecondsSinceEpoch},'
        '"expires":${expires.millisecondsSinceEpoch},'
        '"destination":${jsonEncode(destination)},"payload":$payload}';
    final bytes = utf8.encode(contents).length;
    if (bytes > maxBytes) return null;
    final filename =
        '${timestamp.millisecondsSinceEpoch.toString().padLeft(16, '0')}'
        '-$id.batch.json';
    final file = File('${directory.path}/$filename');
    if (_entries.any((entry) => entry.file.uri == file.uri)) return null;
    // Preserve committed data if writing its replacement fails. A crash
    // before pruning is handled by the same retention check on startup.
    await _atomicWrite(file, contents);
    _unreadableFiles.remove(file.path);
    final entry = OutboxEntry(file, timestamp, expires, bytes);
    _entries.add(entry);
    _sort();
    if (tolerateCleanupFailure) {
      try {
        if (_isOverLimit) await _forgetRemovedBatches(except: entry);
        await _prune();
      } catch (error) {
        // The batch is committed, so callers must not treat it as unsaved and
        // send it again. Pending entries stay indexed, and the next enqueue,
        // drain or startup prunes them.
        log('Faro: Outbox eviction failed (${error.runtimeType}).');
      }
    } else {
      // Legacy import appends in a loop and must stop on a failed eviction.
      await _prune();
    }
    return _entries.contains(entry) ? entry : null;
  }

  Future<void> _importLegacy() async {
    final legacy = legacyFile;
    if (legacy == null) return;
    // ignore: avoid_slow_async_io
    if (!await legacy.exists()) return;
    var index = 0;
    await for (final line
        in legacy
            .openRead()
            .transform(const Utf8Decoder(allowMalformed: true))
            .transform(const LineSplitter())) {
      final id = 'legacy-${index++}';
      if (line.trim().isEmpty) continue;
      try {
        final record = _decodeMap(line);
        final timestamp = _timestamp(record['timestamp']);
        final payload = _payload(record);
        // Deterministic names make an interrupted import safe to repeat.
        await _append(jsonEncode(payload), timestamp, id);
      } on FormatException {
        // A malformed legacy entry must not block valid entries.
      }
    }
    // No delivery starts until migration completes and the old file is removed.
    await _delete(legacy);
  }

  int get _totalBytes => _entries.fold(0, (sum, entry) => sum + entry.bytes);

  bool get _isOverLimit => _entries.length > maxCount || _totalBytes > maxBytes;

  /// Drops batches that another engine removed since the last scan. They must
  /// not count toward the limits, or [_prune] evicts a batch that still fits.
  Future<void> _forgetRemovedBatches({required OutboxEntry except}) async {
    final onDisk = {
      await for (final entity in directory.list(followLinks: false))
        entity.path,
    };
    _entries.removeWhere(
      (entry) => entry != except && !onDisk.contains(entry.file.path),
    );
  }

  void _sort() {
    _entries.sort((left, right) {
      final order = left.timestamp.compareTo(right.timestamp);
      return order == 0 ? left.file.path.compareTo(right.file.path) : order;
    });
  }

  Future<void> _prune() async {
    final now = _clock();
    for (final other in _otherCollectors.entries.toList()) {
      if (!now.isAfter(other.value)) continue;
      await _delete(File(other.key));
      _otherCollectors.remove(other.key);
    }
    for (final entry in _entries.toList()) {
      if (!now.isAfter(entry.expires)) continue;
      await _delete(entry.file);
      _entries.remove(entry);
    }
    if (drainOnly) return;
    while (_isOverLimit) {
      await _delete(_entries.first.file);
      _entries.removeAt(0);
    }
  }

  Future<void> _atomicWrite(File file, String contents) async {
    final temporary = File('${file.path}.tmp');
    try {
      await temporary.writeAsString(contents, flush: true);
      await temporary.rename(file.path);
    } catch (_) {
      // Only an uncommitted write leaves a temporary file. A cleanup error
      // must not hide the original failure; startup removes leftovers.
      try {
        await _delete(temporary);
      } on FileSystemException {
        // Keep the original error.
      }
      rethrow;
    }
  }

  Future<void> _delete(File file) async {
    try {
      await file.delete();
    } on PathNotFoundException {
      // An entry already removed by cleanup needs no further work.
    }
  }
}
