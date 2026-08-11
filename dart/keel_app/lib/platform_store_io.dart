import 'dart:io';

import 'package:keel_core/keel_core.dart';
import 'package:path_provider/path_provider.dart';

import 'sqlite_outbox_store.dart';

/// Where the outbox file goes when nobody says.
///
/// Not the working directory, which is what this used to default to. On
/// Android that is "/", and the failure is an "unable to open database file"
/// at startup that says nothing about why.
///
/// Not the cache directory either — that is what Directory.systemTemp
/// resolves to on Android, and the OS may delete it under storage pressure.
/// An outbox holds work an operator has done and not yet synced; it has to
/// outlive a low-storage event.
///
/// getApplicationSupportDirectory is app-private and survives everything
/// short of uninstall. On desktop it lands under the user's
/// application-support path, which is also an improvement: a dev run no
/// longer scatters keel-outbox.db across whatever directory the command
/// happened to be run from.
Future<String> defaultOutboxDirectory() async {
  final override = Platform.environment['KEEL_OUTBOX_DIR'];
  if (override != null && override.isNotEmpty) return override;
  final dir = await getApplicationSupportDirectory();
  await dir.create(recursive: true);
  return dir.path;
}

/// The real store: SQLite on disk, and on a device SQLCipher.
Future<OutboxStore> openOutboxStore({String? directory}) async {
  final dir = directory ?? await defaultOutboxDirectory();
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
