import 'package:keel_core/keel_core.dart';

/// The web build keeps the outbox in memory.
///
/// A browser tab IS the device here, and a reload loses the outbox. That is a
/// property of running a field app in a browser to demonstrate it, not of the
/// design — the app says so on screen rather than leaving it to be
/// discovered.
/// Async to match the io signature, which has to await a platform directory.
Future<OutboxStore> openOutboxStore({String? directory}) async =>
    InMemoryOutboxStore();

/// Not available on the web: there is no file to encrypt and no keystore to
/// hold a key. Calling it is a programming error rather than a runtime
/// condition, so it throws rather than degrading to something weaker.
Outbox bootstrap({
  required String directory,
  required String key,
  required String deviceId,
  bool requireEncryption = true,
}) =>
    throw UnsupportedError(
        'Encrypted local storage is not available in a browser. The web build '
        'is for demonstration; the field build is Android with SQLCipher.');
