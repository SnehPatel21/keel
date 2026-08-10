import 'dart:io';

import 'package:keel_core/keel_core.dart';

import 'sqlite_outbox_store.dart';

/// The real store: SQLite on disk, and on a device SQLCipher.
OutboxStore openOutboxStore({String? directory}) {
  final dir = directory ?? Platform.environment['KEEL_OUTBOX_DIR'] ?? '.';
  return SqliteOutboxStore.open('$dir/keel-outbox.db');
}

/// Opens the encrypted outbox, or refuses to run.
///
/// [directory] comes from the platform (application support directory) and
/// [key] from the platform keystore. Neither is stored by the app.
///
/// THE REFUSAL IS THE POINT. `PRAGMA key` is silently accepted and ignored by
/// a plain SQLite build, so a build that failed to link SQLCipher produces a
/// plaintext database indistinguishable from an encrypted one — until
/// somebody pulls the device apart. Reading the file header back is the only
/// way to tell, and starting anyway would mean writing regulated process
/// data unencrypted onto a device that leaves the control room.
///
/// Throwing here is deliberately worse than an unhelpful error: the
/// alternative is an app that appears to work.
Outbox bootstrap({
  required String directory,
  required String key,
  required String deviceId,
  bool requireEncryption = true,
}) {
  final path = '$directory/keel-outbox.db';
  final store = SqliteOutboxStore.openEncrypted(path, key);

  if (requireEncryption) {
    final f = File(path);
    // A database that does not exist yet has no header to read; force one.
    if (!f.existsSync() || f.lengthSync() < 16) {
      store.writeCounter(store.readCounter());
    }
    final header = f.readAsBytesSync().take(16).toList();
    if (!looksEncrypted(header)) {
      store.dispose();
      throw StateError(
          'The outbox database at $path is NOT encrypted. PRAGMA key was '
          'accepted and ignored, which means this build is running plain '
          'SQLite rather than SQLCipher. Refusing to start: continuing would '
          'write regulated process data to the device in the clear.');
    }
  }

  return Outbox(store, deviceId: deviceId);
}
