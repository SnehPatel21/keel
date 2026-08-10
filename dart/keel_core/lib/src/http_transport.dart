import 'dart:convert';
import 'dart:io';

import 'outbox.dart';
import 'sync_engine.dart';

/// Speaks §C.1 of the protocol to a Keel server.
///
/// Built on dart:io's HttpClient rather than package:http, to keep keel_core
/// dependency free. This package compiles into an app that ships into
/// air-gapped plants, and every package is an SBOM entry somebody has to
/// justify.
///
/// The class is deliberately thin. It does not decide anything: it serialises,
/// posts, and turns receipts back into states. Every rule about what happens
/// to an operation lives in the database, and a client that re-implemented any
/// of it would be a client that could disagree.
class HttpSyncTransport implements SyncTransport {
  HttpSyncTransport({
    required this.baseUrl,
    required this.token,
    required this.deviceId,
    this.appVersion,
    HttpClient? client,
    Duration? timeout,
  })  : _client = client ?? HttpClient(),
        _timeout = timeout ?? const Duration(seconds: 30);

  /// Stored permanently after login. An operator should never be asked for a
  /// server address twice, and a plant's server does not move.
  final String baseUrl;
  final String token;

  /// Required, and never taken from an operation's payload. An operation
  /// that could name its own device would be an operation that could claim
  /// to come from somewhere else. The server refuses that anyway; the client
  /// should not be able to express it.
  final String deviceId;

  final String? appVersion;

  final HttpClient _client;
  final Duration _timeout;

  void close() => _client.close(force: true);

  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    final uri = Uri.parse('$baseUrl/sync/operations');

    final body = jsonEncode({
      'operations': [
        for (final op in batch)
          {
            'id': op.id,
            'type': _wireType(op.type),
            'deviceId': deviceId,
            'monotonicSeq': op.monotonicSeq,
            'createdAtDevice': op.createdAtDevice.toUtc().toIso8601String(),
            'payload': op.payload,
            if (op.dependsOn.isNotEmpty) 'dependsOn': op.dependsOn,
            if (appVersion != null) 'appVersion': appVersion,
          }
      ],
    });

    final request = await _client.postUrl(uri).timeout(_timeout);
    request.headers
      ..set(HttpHeaders.contentTypeHeader, 'application/json')
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
    request.add(utf8.encode(body));

    final response = await request.close().timeout(_timeout);
    final text = await utf8.decoder.bind(response).join();

    if (response.statusCode == 401 || response.statusCode == 403) {
      // Not retryable, and the operator has to be told something they can
      // act on. Throwing sends the whole batch back to pending, which is
      // right: nothing was applied.
      throw SyncAuthException(_message(text) ??
          'This device is no longer authorised to sync. Ask a supervisor to '
              're-register it. Nothing on this device has been lost.');
    }

    if (response.statusCode >= 500) {
      throw SyncServerException(
          'The server could not accept this batch (${response.statusCode}). '
          'Nothing was applied; it will be sent again.');
    }

    if (response.statusCode != 200) {
      throw SyncServerException(_message(text) ??
          'The server refused this batch (${response.statusCode}).');
    }

    final decoded = jsonDecode(text) as Map<String, Object?>;
    final receipts = (decoded['receipts'] as List?) ?? const [];

    return [
      for (final r in receipts.cast<Map<String, Object?>>())
        Receipt(
          operationId: r['operationId']! as String,
          status: _stateOf(r['status']! as String),
          rejectCode: r['rejectCode'] as String?,
          rejectMessage: r['rejectMessage'] as String?,
          waitingOn: ((r['waitingOn'] as List?) ?? const []).cast<String>(),
          clockSkewMs: (r['clockSkewMs'] as num?)?.toInt(),
        )
    ];
  }

  static String? _message(String body) {
    try {
      final j = jsonDecode(body);
      if (j is Map && j['message'] is String) return j['message'] as String;
    } on FormatException {
      // A server that returned something other than JSON has already told us
      // enough; the status code carries the rest.
    }
    return null;
  }

  /// The server's vocabulary, which is the SQL check constraint's vocabulary.
  static String _wireType(OpType t) => switch (t) {
        OpType.entryDraftSave => 'ENTRY_DRAFT_SAVE',
        OpType.entrySubmit => 'ENTRY_SUBMIT',
        OpType.entryCorrect => 'ENTRY_CORRECT',
        OpType.signatureApply => 'SIGNATURE_APPLY',
        OpType.attachmentRef => 'ATTACHMENT_REF',
        OpType.handoverItemAck => 'HANDOVER_ITEM_ACK',
        OpType.roundStart => 'ROUND_START',
        OpType.roundAbandon => 'ROUND_ABANDON',
      };

  static OpState _stateOf(String s) => switch (s) {
        'ACCEPTED' => OpState.accepted,
        'DUPLICATE' => OpState.duplicate,
        'WAITING' => OpState.waiting,
        'REJECTED' => OpState.rejected,
        // An unrecognised status is NOT treated as success. A newer server
        // saying something this client does not understand must leave the
        // operation outstanding, not silently settle it.
        _ => OpState.pending,
      };

}

/// Terminal: a revoked token or a retired device. Retrying cannot fix it, so
/// the engine rethrows rather than looping while the operator is told nothing.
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
