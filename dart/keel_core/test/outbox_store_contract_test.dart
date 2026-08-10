import 'dart:io';

import 'package:keel_core/keel_core.dart';
import 'package:test/test.dart';

/// Runs the store contract against the two implementations in this package.
///
/// The same contract runs against the SQLite store in keel_app. That is the
/// point of it living in `lib/`: the store that actually ships to a plant is
/// SQLCipher on a rugged Android device, and the only way to be sure it
/// behaves is to write down what "behaves" means once and hold every
/// implementation to it.
void main() {
  group('InMemoryOutboxStore', () {
    for (final c in outboxStoreContract()) {
      test(c.name, () {
        // One store instance reused, so "reopen" means "read it again".
        final store = InMemoryOutboxStore();
        c.run(() => store);
      });
    }
  });

  group('FileOutboxStore', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('keel-contract-'));
    tearDown(() => dir.deleteSync(recursive: true));

    for (final c in outboxStoreContract()) {
      test(c.name, () {
        // A NEW store over the same file each time: this is the real thing
        // being tested, because it exercises reload from durable storage
        // rather than from anything held in memory.
        final path = '${dir.path}/outbox.jsonl';
        c.run(() => FileOutboxStore(path));
      });
    }
  });

  group('FileOutboxStore durability', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('keel-durable-'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a half-written final line is discarded, not fatal', () {
      final path = '${dir.path}/outbox.jsonl';
      final box = Outbox(FileOutboxStore(path), deviceId: 'd');
      for (var i = 0; i < 5; i++) {
        box.add(type: OpType.entrySubmit, payload: {'n': i});
      }

      // A crash mid-write. The append-only format exists so this costs the
      // tail and nothing else.
      File(path).writeAsStringSync('{"id":"019fe800-0000-7000-8000-0000',
          mode: FileMode.append, flush: true);

      final reopened = Outbox(FileOutboxStore(path), deviceId: 'd');
      expect(reopened.all, hasLength(5),
          reason: 'a torn final line must not take the file with it');
    });

    test('the counter survives a crash between issuing and appending', () {
      final path = '${dir.path}/outbox.jsonl';
      final store = FileOutboxStore(path);
      final box = Outbox(store, deviceId: 'd');
      box.add(type: OpType.entrySubmit, payload: {'n': 1});

      // The counter is written BEFORE the operation, so a crash in between
      // wastes a number rather than reusing one. Wasting is free; reusing
      // gets the device quarantined.
      final wasted = box.nextSeq();

      final reopened = Outbox(FileOutboxStore(path), deviceId: 'd');
      expect(reopened.nextSeq(), greaterThan(wasted),
          reason: 'a sequence number issued but never used was handed out again');
    });
  });
}
