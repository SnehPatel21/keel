import 'outbox.dart';
import 'sync_engine.dart';

/// The web build has no dart:io, so it has no transport.
///
/// Everything else works: readings are captured, the outbox holds them, the
/// ledger shows them. Only the wire is missing, and it says so rather than
/// failing in a way that looks like a network problem.
class HttpSyncTransport implements SyncTransport {
  HttpSyncTransport({
    required this.baseUrl,
    required this.token,
    required this.deviceId,
    this.appVersion,
  });

  final String baseUrl;
  final String token;
  final String deviceId;
  final String? appVersion;

  void close() {}

  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async =>
      throw SyncUnsupportedException(
          'This is the web build, which has no network transport. Everything '
          'on this screen is real -- the readings are captured and held -- but '
          'syncing needs the desktop or Android build. Run '
          'scripts/demo.ps1 -Target windows.');
}

/// Terminal: retrying will not add a transport to the browser.
class SyncUnsupportedException implements TerminalSyncException {
  SyncUnsupportedException(this.message);
  @override
  final String message;
  @override
  String toString() => message;
}

/// Declared so both builds expose the same names.
class SyncAuthException implements TerminalSyncException {
  SyncAuthException(this.message);
  @override
  final String message;
  @override
  String toString() => message;
}

class SyncServerException implements Exception {
  SyncServerException(this.message);
  final String message;
  @override
  String toString() => message;
}
