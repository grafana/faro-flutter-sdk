import 'dart:convert';
import 'dart:io';

import 'package:faro/src/offline_transport/outbox_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockFile extends Mock implements File {}

class _MockDirectory extends Mock implements Directory {}

final class _FailingWrites extends IOOverrides {
  _FailingWrites(this.stage);

  final String stage;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.batch.json.tmp')) return file;
    final failing = _MockFile();
    when(() => failing.writeAsString(any(), flush: true)).thenAnswer((call) {
      if (stage == 'write') {
        throw FileSystemException('Injected write failure', path);
      }
      return file.writeAsString(
        call.positionalArguments.single as String,
        flush: true,
      );
    });
    when(
      () => failing.rename(any()),
    ).thenThrow(FileSystemException('Injected rename failure', path));
    when(failing.delete).thenAnswer((_) => file.delete());
    return failing;
  }
}

/// Fails deletes of committed batch files, as a failed eviction would.
final class _FailingDeletes extends IOOverrides {
  bool blocked = true;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (!path.endsWith('.batch.json')) return file;
    final failing = _MockFile();
    when(() => failing.path).thenReturn(path);
    when(() => failing.uri).thenReturn(file.uri);
    when(failing.length).thenAnswer((_) => file.length());
    when(failing.readAsString).thenAnswer((_) => file.readAsString());
    when(failing.delete).thenAnswer((_) {
      if (blocked) {
        throw FileSystemException('Injected delete failure', path);
      }
      return file.delete();
    });
    return failing;
  }
}

void main() {
  late Directory root;
  late DateTime now;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('faro_outbox_store_');
    now = DateTime.utc(2026, 11, 12);
  });
  tearDown(() async => root.delete(recursive: true));

  OutboxStore store({
    int count = 1000,
    int bytes = 100000,
    File? legacy,
    String destination = 'collector-a',
    Duration maxAge = const Duration(days: 3),
    bool drainOnly = false,
  }) {
    return OutboxStore(
      directory: Directory('${root.path}/outbox'),
      destination: destination,
      maxCount: count,
      maxBytes: bytes,
      maxAge: maxAge,
      drainOnly: drainOnly,
      legacyFile: legacy,
      clock: () => now,
    );
  }

  group('OutboxStore:', () {
    test('retries only failed files after indexing a full outbox', () async {
      final directory = _MockDirectory();
      final files = <File>[];
      final deleted = <String>{};
      final reads = <String, int>{};
      var blocked = true;
      for (var index = 0; index < 1000; index++) {
        final file = _MockFile();
        final path = '${root.path}/$index.batch.json';
        final contents = jsonEncode({
          'version': 1,
          'destination': 'collector-a',
          'timestamp': now.millisecondsSinceEpoch + index,
          'payload': {'id': index},
        });
        when(() => file.path).thenReturn(path);
        when(() => file.uri).thenReturn(Uri.file(path));
        when(file.length).thenAnswer((_) async => utf8.encode(contents).length);
        when(file.readAsString).thenAnswer((_) async {
          reads[path] = (reads[path] ?? 0) + 1;
          if (index == 0 && blocked) {
            throw const FileSystemException('Injected read failure');
          }
          return contents;
        });
        when(file.delete).thenAnswer((_) async {
          deleted.add(path);
          return file;
        });
        files.add(file);
      }
      when(() => directory.path).thenReturn(root.path);
      when(
        () => directory.create(recursive: true),
      ).thenAnswer((_) async => directory);
      when(() => directory.list(followLinks: false)).thenAnswer(
        (_) => Stream.fromIterable(
          files.where((file) => !deleted.contains(file.path)),
        ),
      );
      final cache = OutboxStore(
        destination: 'collector-a',
        directory: directory,
        maxCount: 1000,
        maxBytes: 1000000,
        maxAge: const Duration(days: 3),
        clock: () => now,
      );
      await cache.retryUnreadableFiles();
      final entries = await cache.pending();
      expect(entries, hasLength(999));
      for (final entry in entries) {
        await cache.pending();
        await cache.remove(entry);
      }
      expect(reads.values.every((count) => count == 1), isTrue);
      expect(await cache.pending(), isEmpty);
      expect(cache.hasUnreadableFiles, isTrue);
      await cache.retryUnreadableFiles();
      expect(reads[files.first.path], 2);
      expect(reads[files.last.path], 1);
      blocked = false;
      await cache.retryUnreadableFiles();
      expect(await cache.pending(), hasLength(1));
      expect(reads[files.first.path], 3);
      expect(cache.hasUnreadableFiles, isFalse);
      await cache.retryUnreadableFiles();
      expect(reads[files.first.path], 3);
      verify(() => directory.list(followLinks: false)).called(1);
    });

    for (final recovery in [
      'deleted',
      'corrupt',
      'expired',
      'oversized',
      'clear',
    ]) {
      test('handles $recovery files after a failed startup read', () async {
        final directory = _MockDirectory();
        final realDirectory = Directory('${root.path}/outbox');
        await realDirectory.create();
        final file = File('${realDirectory.path}/blocked.batch.json');
        await file.writeAsString(
          jsonEncode({
            'version': 1,
            'destination': 'collector-a',
            'timestamp': now.millisecondsSinceEpoch,
            'payload': {'id': 'blocked'},
          }),
        );
        final wrapped = _MockFile();
        when(() => wrapped.path).thenReturn(file.path);
        when(() => wrapped.uri).thenReturn(file.uri);
        when(wrapped.length).thenAnswer((_) => file.length());
        var blocked = true;
        when(wrapped.readAsString).thenAnswer((_) {
          if (blocked) throw const FileSystemException('Injected read failure');
          return file.readAsString();
        });
        when(wrapped.delete).thenAnswer((_) => file.delete());
        when(() => directory.path).thenReturn(realDirectory.path);
        when(
          () => directory.create(recursive: true),
        ).thenAnswer((_) async => realDirectory);
        when(
          () => directory.list(followLinks: false),
        ).thenAnswer((_) => Stream.fromIterable([wrapped]));
        final cache = OutboxStore(
          destination: 'collector-a',
          directory: directory,
          maxCount: 1000,
          maxBytes: 1000,
          maxAge: const Duration(days: 3),
          clock: () => now,
        );
        expect(await cache.pending(), isEmpty);
        expect(cache.hasUnreadableFiles, isTrue);
        blocked = false;
        switch (recovery) {
          case 'deleted':
            await file.delete();
          case 'corrupt':
            await file.writeAsString('broken');
          case 'expired':
            now = now.add(const Duration(days: 4));
          case 'oversized':
            await file.writeAsString('x' * 1001);
          case 'clear':
            await cache.clear();
        }
        await cache.retryUnreadableFiles();
        expect(cache.hasUnreadableFiles, isFalse);
        expect(await cache.pending(), isEmpty);
        expect(file.existsSync(), isFalse);
      });
    }

    for (final (limit, stage) in [
      ('count', 'write'),
      ('count', 'rename'),
      ('bytes', 'write'),
      ('bytes', 'rename'),
    ]) {
      test('failed $stage preserves batches at the $limit cap', () async {
        final cache = store(
          count: limit == 'count' ? 1 : 1000,
          bytes: limit == 'bytes' ? 130 : 100000,
        );
        final original = await cache.enqueue('{"id":1}');
        now = now.add(const Duration(seconds: 1));
        await IOOverrides.runWithIOOverrides(() async {
          await expectLater(
            cache.enqueue('{"id":2}'),
            throwsA(isA<FileSystemException>()),
          );
        }, _FailingWrites(stage));
        expect(original?.file.existsSync(), isTrue);
        final retained = await store().pending();
        expect(await retained.single.readPayload(), {'id': 1});
        await cache.enqueue('{"id":3}');
        expect(await (await cache.pending()).single.readPayload(), {'id': 3});
      });
    }

    test('a failed eviction after commit still reports the batch', () async {
      final failures = _FailingDeletes();
      await IOOverrides.runWithIOOverrides(() async {
        // Both batches are created in the zone, so eviction uses a file whose
        // delete fails after the second batch has been renamed into place.
        final cache = store(count: 1);
        await cache.enqueue('{"id":1}');
        now = now.add(const Duration(seconds: 1));
        final saved = await cache.enqueue('{"id":2}');
        expect(saved, isNotNull);
        // Both batches are on disk until eviction succeeds.
        final committed = root
            .listSync(recursive: true)
            .map((entity) => entity.path)
            .where((path) => path.endsWith('.batch.json'));
        expect(committed, hasLength(2));
        expect(
          committed.map((path) => path.split(RegExp(r'[\\/]')).last),
          contains(saved!.file.uri.pathSegments.last),
        );
        failures.blocked = false;
        final pending = await cache.pending();
        expect(await pending.single.readPayload(), {'id': 2});
      }, failures);
    });

    test('a failed delete on remove does not make the batch pending', () async {
      final failures = _FailingDeletes();
      await IOOverrides.runWithIOOverrides(() async {
        final cache = store();
        final entry = await cache.enqueue('{"id":1}');
        await expectLater(
          cache.remove(entry!),
          throwsA(isA<FileSystemException>()),
        );
        expect(await cache.pending(), isEmpty);
      }, failures);
    });

    test('leaves batches for another collector until they expire', () async {
      await store().enqueue('{"id":1}');
      final other = store(destination: 'collector-b');
      expect(await other.pending(), isEmpty);
      // An engine that uses that collector can still deliver the batch.
      expect(await store().pending(), hasLength(1));

      now = now.add(const Duration(days: 4));
      expect(await other.pending(), isEmpty);
      expect(
        root
            .listSync(recursive: true)
            .where((entity) => entity.path.endsWith('.batch.json')),
        isEmpty,
      );
    });

    test('refresh finds what another engine saved and removed', () async {
      final first = store();
      final second = store();
      await first.enqueue('{"id":1}');
      expect(await second.pending(), hasLength(1));
      await first.enqueue('{"id":2}');
      expect(await second.pending(), hasLength(1));

      await second.refresh();
      final entries = await second.pending();
      expect(entries, hasLength(2));

      await second.remove(entries.first);
      await first.refresh();
      expect(await first.pending(), hasLength(1));
    });

    test('refresh counts batches of all engines toward the limit', () async {
      final first = store(count: 2);
      final second = store(count: 2);
      await second.pending();
      await first.enqueue('{"id":1}');
      await first.enqueue('{"id":2}');
      await second.enqueue('{"id":3}');
      await second.refresh();
      expect(await second.pending(), hasLength(2));
      expect(await store().pending(), hasLength(2));
    });

    test('batches another engine removed do not cause an eviction', () async {
      const text = '0123456789';
      final size = (await store().enqueue('{"id":1,"text":"$text"}'))!.bytes;
      await store().clear();

      for (final limits in [
        (count: 2, bytes: 100000),
        (count: 1000, bytes: size * 2),
      ]) {
        OutboxStore limited() =>
            store(count: limits.count, bytes: limits.bytes);
        final first = limited();
        final second = limited();
        await first.enqueue('{"id":1,"text":"$text"}');
        now = now.add(const Duration(seconds: 1));
        await first.enqueue('{"id":2,"text":"$text"}');
        // The oldest batch stays, for example because it was unreadable.
        await second.remove((await second.pending()).last);

        now = now.add(const Duration(seconds: 1));
        await first.enqueue('{"id":3,"text":"$text"}');
        final left = [
          for (final entry in await store().pending())
            (await entry.readPayload())['id'],
        ];
        expect(left, [1, 3]);
        await store().clear();
      }
    });

    test('a drain-only store goes by the saved expiry alone', () async {
      await store().enqueue('{"id":1}');
      await store().enqueue('{"id":2,"text":"${'x' * 200}"}');
      OutboxStore drainOnly() => store(
        count: 1,
        bytes: 1,
        maxAge: const Duration(hours: 1),
        drainOnly: true,
      );
      now = now.add(const Duration(days: 2));
      expect(await drainOnly().pending(), hasLength(2));

      now = now.add(const Duration(days: 2));
      final later = drainOnly();
      expect(await later.pending(), isEmpty);
      expect(later.directory.listSync(), isEmpty);
    });

    test('batches of other collectors go by their saved expiry', () async {
      await store(destination: 'collector-b').enqueue('{"id":1}');
      final other = store(maxAge: const Duration(hours: 1));
      now = now.add(const Duration(days: 2));
      expect(await other.pending(), isEmpty);
      expect(await store(destination: 'collector-b').pending(), hasLength(1));
    });

    test('a batch without a saved expiry uses the own maximum age', () async {
      final entry = await store().enqueue('{"id":1}');
      final record =
          jsonDecode(await entry!.file.readAsString()) as Map<String, dynamic>
            ..remove('expires');
      await entry.file.writeAsString(jsonEncode(record));
      now = now.add(const Duration(days: 2));
      expect(await store(drainOnly: true).pending(), hasLength(1));
      now = now.add(const Duration(days: 2));
      expect(await store(drainOnly: true).pending(), isEmpty);
    });

    test('removes stale retry files of other collectors', () async {
      final other = store(destination: 'collector-b');
      await other.writeRetryState(now, 1);
      final file = File('${other.directory.path}/retry-collector-b.json');
      await store().pending();
      expect(file.existsSync(), isTrue);
      await file.setLastModified(
        DateTime.now().subtract(const Duration(days: 2)),
      );
      await store().pending();
      expect(file.existsSync(), isFalse);
    });

    test('a write in progress survives another engine starting', () async {
      final cache = store();
      await cache.pending();
      final writing = File('${cache.directory.path}/new.batch.json.tmp');
      await writing.writeAsString('partial');
      final abandoned = File('${cache.directory.path}/old.batch.json.tmp');
      await abandoned.writeAsString('partial');
      await abandoned.setLastModified(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      await store().pending();
      expect(writing.existsSync(), isTrue);
      expect(abandoned.existsSync(), isFalse);
    });

    test('collectors keep separate retry deadlines', () async {
      final other = store(destination: 'collector-b');
      final deadline = now.add(const Duration(minutes: 5));
      await store().writeRetryState(deadline, 3);
      await other.writeRetryState(deadline, 1);
      await other.writeRetryState(null, 0);
      expect((await store().readRetryState()).failures, 3);
    });

    test('ignores a retry deadline saved for another collector', () async {
      await store().writeRetryState(now.add(const Duration(minutes: 5)), 3);
      final other = await store(destination: 'collector-b').readRetryState();
      expect(other.retryAt, isNull);
      expect(other.failures, 0);
      final same = await store().readRetryState();
      expect(same.failures, 3);
    });

    test('legacy import stops on a failed eviction', () async {
      final legacy = File('${root.path}/rum_log.json');
      await legacy.writeAsString(
        [1, 2]
            .map(
              (id) => jsonEncode({
                'timestamp': now
                    .subtract(Duration(seconds: 10 - id))
                    .millisecondsSinceEpoch,
                'payload': {'id': id},
              }),
            )
            .join('\n'),
      );
      final failures = _FailingDeletes();
      await IOOverrides.runWithIOOverrides(() async {
        final cache = store(count: 1, legacy: legacy);
        await expectLater(
          cache.importLegacy(),
          throwsA(isA<FileSystemException>()),
        );
        expect(legacy.existsSync(), isTrue);
        failures.blocked = false;
        await cache.importLegacy();
        final pending = await cache.pending();
        expect(await pending.single.readPayload(), {'id': 2});
        expect(legacy.existsSync(), isFalse);
      }, failures);
    });

    test('unreadable startup file does not block valid batches', () async {
      final cache = store();
      final first = await cache.enqueue('{"id":1}');
      now = now.add(const Duration(seconds: 1));
      final second = await cache.enqueue('{"id":2}');
      if (first == null || second == null) fail('Expected two saved batches.');
      final unreadable = _MockFile();
      when(() => unreadable.path).thenReturn(first.file.path);
      when(unreadable.length).thenAnswer((_) => first.file.length());
      var blocked = true;
      when(unreadable.readAsString).thenAnswer((_) {
        if (blocked) throw const FileSystemException('Injected read failure');
        return first.file.readAsString();
      });
      final directory = _MockDirectory();
      when(() => directory.path).thenReturn(cache.directory.path);
      when(
        () => directory.create(recursive: true),
      ).thenAnswer((_) async => cache.directory);
      when(
        () => directory.list(followLinks: false),
      ).thenAnswer((_) => Stream.fromIterable([unreadable, second.file]));
      final recovered = OutboxStore(
        destination: 'collector-a',
        directory: directory,
        maxCount: 1000,
        maxBytes: 100000,
        maxAge: const Duration(days: 3),
        clock: () => now,
      );
      expect(await (await recovered.pending()).single.readPayload(), {'id': 2});
      expect(recovered.hasUnreadableFiles, isTrue);
      expect(first.file.existsSync(), isTrue);
      for (var index = 0; index < 10; index++) {
        expect(await recovered.pending(), hasLength(1));
      }
      verify(() => directory.list(followLinks: false)).called(1);
      blocked = false;
      await recovered.retryUnreadableFiles();
      expect(await recovered.pending(), hasLength(2));
      expect(recovered.hasUnreadableFiles, isFalse);
    });

    test(
      'an interrupted legacy import does not duplicate committed entries',
      () async {
        final legacy = File('${root.path}/rum_log.json');
        final record = {
          'timestamp': now.millisecondsSinceEpoch,
          'payload': {'id': 1},
        };
        await legacy.writeAsString(jsonEncode(record));
        final cache = store(legacy: legacy);
        await cache.directory.create();
        final stamp = now.millisecondsSinceEpoch.toString().padLeft(16, '0');
        await File(
          '${cache.directory.path}/$stamp-legacy-0.batch.json',
        ).writeAsString(
          jsonEncode({'version': 1, 'destination': 'collector-a', ...record}),
        );
        await cache.importLegacy();
        expect(await cache.pending(), hasLength(1));
        expect(legacy.existsSync(), isFalse);
      },
    );

    test('invalid timestamps cannot block valid stored batches', () async {
      final cache = store();
      await cache.enqueue('{"id":1}');
      await File('${cache.directory.path}/bad.batch.json').writeAsString(
        '{"version":1,"timestamp":-9223372036854775808,"payload":{}}',
      );
      expect(await store().pending(), hasLength(1));
    });

    test('recovers the exact committed payload after recreation', () async {
      final payload = {
        'unknown': {'original': true},
        'meta': {'session': 'old'},
      };
      final entry = await store().enqueue(jsonEncode(payload));
      expect(entry, isNotNull);
      final recovered = await store().pending();
      expect(recovered, hasLength(1));
      expect(await recovered.single.readPayload(), payload);
    });

    test('serializes concurrent writes without losing any batches', () async {
      final cache = store();
      await Future.wait(
        List.generate(20, (index) => cache.enqueue('{"id":$index}')),
      );
      final entries = await cache.pending();
      expect(entries, hasLength(20));
      final payloads = await Future.wait(
        entries.map((entry) => entry.readPayload()),
      );
      expect(
        payloads.map((payload) => payload['id']),
        unorderedEquals(List.generate(20, (index) => index)),
      );
    });

    test('evicts the oldest batch at the count limit', () async {
      final cache = store(count: 2);
      await cache.enqueue('{"id":1}');
      now = now.add(const Duration(seconds: 1));
      await cache.enqueue('{"id":2}');
      now = now.add(const Duration(seconds: 1));
      await cache.enqueue('{"id":3}');
      final entries = await cache.pending();
      expect(await entries.first.readPayload(), {'id': 2});
      expect(await entries.last.readPayload(), {'id': 3});
    });

    test(
      'enforces actual encoded bytes including unicode and envelope',
      () async {
        final cache = store(bytes: 160);
        await cache.enqueue('{"id":"\u00e9\u00e9\u00e9\u00e9"}');
        now = now.add(const Duration(seconds: 1));
        await cache.enqueue('{"id":"second"}');
        final entries = await cache.pending();
        expect(
          entries.fold(0, (sum, entry) => sum + entry.bytes),
          lessThanOrEqualTo(160),
        );
        for (final entry in entries) {
          expect(entry.bytes, await entry.file.length());
        }
      },
    );

    test('rejects an oversized batch without evicting saved data', () async {
      final cache = store(bytes: 150);
      await cache.enqueue('{"id":1}');
      expect(await cache.enqueue(jsonEncode({'large': 'x' * 200})), isNull);
      expect(await cache.pending(), hasLength(1));
    });

    test('expires batches without attempting network delivery', () async {
      final cache = store();
      await cache.enqueue('{"id":1}');
      now = now.add(const Duration(days: 4));
      expect(await cache.pending(), isEmpty);
      expect(await store().pending(), isEmpty);
    });

    test('skips corrupt records and uncommitted temporary files', () async {
      final cache = store();
      await cache.enqueue('{"id":1}');
      await File(
        '${cache.directory.path}/corrupt.batch.json',
      ).writeAsString('broken');
      await File(
        '${cache.directory.path}/partial.batch.json.tmp',
      ).writeAsString('partial');
      final recovered = await store().pending();
      expect(recovered, hasLength(1));
      expect(await recovered.single.readPayload(), {'id': 1});
    });

    test(
      'imports valid legacy entries and preserves historical metadata',
      () async {
        final legacy = File('${root.path}/rum_log.json');
        final original = {
          'meta': {
            'session': {'id': 'old'},
          },
          'events': [
            {'name': 'saved'},
          ],
        };
        final line = jsonEncode({
          'timestamp': now.millisecondsSinceEpoch,
          'payload': original,
        });
        await legacy.writeAsString('bad-json\n$line\n');
        final cache = store(legacy: legacy);
        await cache.importLegacy();
        final entries = await cache.pending();
        expect(entries, hasLength(1));
        expect(await entries.single.readPayload(), original);
        expect(legacy.existsSync(), isFalse);
        expect(await store(legacy: legacy).pending(), hasLength(1));
      },
    );

    test('persists retry deadlines across restart', () async {
      final deadline = now.add(const Duration(minutes: 5));
      await store().writeRetryState(deadline, 3);
      expect(await store().readRetryState(), (retryAt: deadline, failures: 3));
      final cache = store();
      await cache.writeRetryState(null, 0);
      expect(await cache.readRetryState(), (retryAt: null, failures: 0));
    });

    test('clear discards legacy data without migrating it', () async {
      final legacy = File('${root.path}/rum_log.json');
      await legacy.writeAsString('sensitive-invalid-data');
      final cache = store(legacy: legacy);
      await cache.clear();
      expect(legacy.existsSync(), isFalse);
      expect(await cache.pending(), isEmpty);
    });

    test(
      'a storage error releases the operation lock for later recovery',
      () async {
        final cache = store();
        await File(cache.directory.path).writeAsString('blocks-directory');
        await expectLater(
          cache.enqueue('{"id":1}'),
          throwsA(isA<FileSystemException>()),
        );
        await File(cache.directory.path).delete();
        await cache.enqueue('{"id":2}');
        expect(await cache.pending(), hasLength(1));
      },
    );
  });
}
