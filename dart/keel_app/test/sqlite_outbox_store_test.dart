import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:keel_app/platform_store_io.dart';
import 'package:keel_app/sqlite_outbox_store.dart';
import 'package:keel_core/keel_core.dart';

/// The SQLite store runs the SAME contract as the in-memory and file stores.
///
/// That is the whole reason the contract lives in keel_core's `lib/`: three
/// implementations, one definition of what "behaves correctly" means, and no
/// opportunity for the one that actually ships to a plant to be held to a
/// weaker standard than the one used in tests.
void main() {
  group('SqliteOutboxStore', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('keel-sqlite-'));
    tearDown(() => dir.deleteSync(recursive: true));

    for (final c in outboxStoreContract()) {
      test(c.name, () {
        // A NEW store over the same file each time `open()` is called: that
        // models the app being killed and relaunched, which is the property
        // the whole offline story rests on.
        final path = '${dir.path}/outbox.db';
        final opened = <SqliteOutboxStore>[];
        try {
          c.run(() {
            final s = SqliteOutboxStore.open(path);
            opened.add(s);
            return s;
          });
        } finally {
          for (final s in opened) {
            s.dispose();
          }
        }
      });
    }
  });

  group('SqliteOutboxStore durability', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('keel-sqlite-d-'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('a state change updates in place rather than appending a new row', () {
      final path = '${dir.path}/outbox.db';
      final store = SqliteOutboxStore.open(path);
      final box = Outbox(store, deviceId: 'd');
      final op = box.add(type: OpType.entrySubmit, payload: {'n': 1});

      for (final state in [OpState.inFlight, OpState.accepted]) {
        op.state = state;
        box.record(op);
      }
      store.dispose();

      final reopened = SqliteOutboxStore.open(path);
      // The file store would hold three records for this operation and
      // resolve them on load. Here there is one row, which is why a month's
      // backlog reloads in constant work per operation rather than per
      // state change.
      expect(reopened.load(), hasLength(1));
      expect(reopened.load().single.state, OpState.accepted);
      reopened.dispose();
    });

    test('a settled operation is never deleted', () {
      final path = '${dir.path}/outbox.db';
      final store = SqliteOutboxStore.open(path);
      final box = Outbox(store, deviceId: 'd');
      final op = box.add(type: OpType.entrySubmit, payload: {'n': 1});
      op.state = OpState.accepted;
      box.record(op);
      store.dispose();

      final reopened = SqliteOutboxStore.open(path);
      // The ledger has to be able to show what happened to something, and
      // "it is gone" is not an answer an operator can act on.
      expect(reopened.load(), hasLength(1));
      expect(reopened.load().single.state, OpState.accepted);
      reopened.dispose();
    });

    test('2,000 operations reload quickly enough to open a screen on', () {
      final path = '${dir.path}/outbox.db';
      final store = SqliteOutboxStore.open(path);
      final box = Outbox(store, deviceId: 'd');
      for (var i = 0; i < 2000; i++) {
        box.add(type: OpType.entrySubmit, payload: {'n': i});
      }
      store.dispose();

      final sw = Stopwatch()..start();
      final reopened = SqliteOutboxStore.open(path);
      final loaded = reopened.load();
      sw.stop();
      reopened.dispose();

      expect(loaded, hasLength(2000));
      // A 30-day backlog is the case this has to survive, and the ledger
      // screen reads the whole outbox. Generous on a desktop, but a
      // regression past this would be visible in the hand.
      expect(sw.elapsedMilliseconds, lessThan(2000),
          reason: 'loading a 30-day backlog took ${sw.elapsedMilliseconds} ms');
    });
  });

  group('encryption', () {
    late Directory dir;

    setUp(() => dir = Directory.systemTemp.createTempSync('keel-cipher-'));
    tearDown(() => dir.deleteSync(recursive: true));

    /// The check that keeps a build misconfiguration from shipping plaintext.
    ///
    /// This machine has plain SQLite, so `PRAGMA key` is accepted and
    /// IGNORED and the file is written in the clear. What is asserted here
    /// is that the detector NOTICES — because on a device where SQLCipher
    /// failed to link, that is exactly the situation, and the app must
    /// refuse to start rather than quietly write regulated data unencrypted.
    test('a plaintext database is detected as unencrypted', () {
      final path = '${dir.path}/outbox.db';
      final store = SqliteOutboxStore.openEncrypted(path, 'a-key-from-keystore');
      Outbox(store, deviceId: 'd')
          .add(type: OpType.entrySubmit, payload: {'n': 1});
      store.dispose();

      final header = File(path).readAsBytesSync().take(16).toList();

      expect(looksEncrypted(header), isFalse,
          reason: 'This build has plain SQLite, so PRAGMA key was ignored and '
              'the file is plaintext. The detector must say so — on a device '
              'this is what a failed SQLCipher link looks like.');
    });

    test('the detector recognises a header that is not plain SQLite', () {
      // What SQLCipher produces: encrypted from byte zero, so the magic
      // string is absent.
      expect(looksEncrypted([0x9f, 0x2c, 0x11, 0x00, 0xde, 0xad, 0xbe, 0xef]),
          isTrue);
      // And what plain SQLite produces: "SQLite format 3" then a NUL.
      expect(looksEncrypted([...'SQLite format 3'.codeUnits, 0]), isFalse);
    });

    // THE REFUSAL, exercised against the exact situation it exists for.
    //
    // This machine has plain SQLite, which is what a device whose SQLCipher
    // link failed looks like. bootstrap() must refuse: an app that starts
    // anyway writes regulated process data to the device in the clear, and
    // appears to work while doing it.
    test('bootstrap refuses to start when the database is not encrypted', () {
      expect(
        () => bootstrap(
            directory: dir.path, key: 'a-key-from-keystore', deviceId: 'd'),
        throwsA(isA<StateError>().having((e) => e.message, 'message',
            allOf(contains('NOT encrypted'), contains('Refusing to start')))),
      );
    });

    test('the check can be waived only explicitly, and then it works', () {
      // A desktop build where the operating system provides encryption at
      // rest is a legitimate case. It has to be asked for by name.
      final box = bootstrap(
          directory: dir.path,
          key: 'unused',
          deviceId: 'd',
          requireEncryption: false);

      box.add(type: OpType.entrySubmit, payload: {'n': 1});
      expect(box.outstanding, hasLength(1));

      // Windows will not delete a directory holding an open file, so the
      // handle has to be released before tearDown. On a device this is the
      // app being closed.
      (box.store as SqliteOutboxStore).dispose();
    });
  });
}
