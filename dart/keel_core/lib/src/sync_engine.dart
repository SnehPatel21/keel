import 'outbox.dart';

/// A typed receipt. Never a bare HTTP 200.
///
/// Every operation gets one of these, including the refused ones, because a
/// device must always be able to re-read what happened to something it sent.
class Receipt {
  const Receipt({
    required this.operationId,
    required this.status,
    this.rejectCode,
    this.rejectMessage,
    this.waitingOn = const [],
    this.clockSkewMs,
  });

  final String operationId;
  final OpState status; // accepted | duplicate | waiting | rejected
  final String? rejectCode;
  final String? rejectMessage;
  final List<String> waitingOn;

  /// Computed server-side from receipt time. The device is told, and flagged
  /// -- never rejected. Refusing a skewed entry loses field data, and losing
  /// field data is how you lose the plant's trust.
  final int? clockSkewMs;
}

class SyncBatchResult {
  SyncBatchResult({
    required this.submitted,
    required this.accepted,
    required this.duplicate,
    required this.waiting,
    required this.rejected,
    required this.failed,
  });

  final int submitted;
  final int accepted;
  final int duplicate;
  final int waiting;
  final int rejected;

  /// Sent but no receipt came back — a dropped connection. They stay
  /// outstanding and are resent, which is safe because the server
  /// de-duplicates on the operation id.
  final int failed;

  int get settled => accepted + duplicate + rejected;
}

/// A failure that retrying cannot fix.
///
/// A revoked token, a device that has been retired, a client too old for the
/// server. The engine puts the batch back — nothing was applied — and then
/// RETHROWS, because the alternative is a device that retries forever while
/// the operator watches a pending count that never moves and is told nothing.
/// The link being down is a different thing and is handled differently.
abstract class TerminalSyncException implements Exception {
  String get message;
}

/// How a batch reaches the server. Deliberately abstract: the engine's logic
/// is what has to be right, and it is testable without a network.
abstract class SyncTransport {
  /// Returns a receipt per operation. Throwing means the batch did not
  /// arrive; returning fewer receipts than operations means the connection
  /// dropped part-way, which is a different thing and is handled differently.
  Future<List<Receipt>> submit(List<PendingOperation> batch);
}

class SyncProgress {
  const SyncProgress(this.done, this.total);
  final int done;
  final int total;
  double get fraction => total == 0 ? 1.0 : done / total;
}

/// Drains the outbox.
///
/// The engine never deletes anything and never mutates a payload. Its only
/// job is to move operations to the server and record what the server said,
/// which is why a crash at any point in it is survivable: on relaunch the
/// outbox is reloaded and whatever was not settled is simply sent again.
class SyncEngine {
  SyncEngine(this.outbox, this.transport, {this.batchSize = 100});

  final Outbox outbox;
  final SyncTransport transport;
  final int batchSize;

  DateTime? lastSuccessfulSync;

  /// Sends everything outstanding, in batches, honouring dependencies.
  Future<SyncBatchResult> sync({void Function(SyncProgress)? onProgress}) async {
    final pending = _ordered(outbox.outstanding);

    var accepted = 0, duplicate = 0, waiting = 0, rejected = 0, failed = 0;
    var done = 0;

    for (var i = 0; i < pending.length; i += batchSize) {
      final batch = pending.sublist(
          i, i + batchSize > pending.length ? pending.length : i + batchSize);

      for (final op in batch) {
        op.state = OpState.inFlight;
        op.attemptCount += 1;
        outbox.record(op);
      }

      List<Receipt> receipts;
      try {
        receipts = await transport.submit(batch);
      } on TerminalSyncException {
        // Retrying will not fix this. Put the batch back — nothing was
        // applied — and let it out, so the operator is told rather than
        // watching a pending count that never moves.
        for (final op in batch) {
          op.state = OpState.pending;
          outbox.record(op);
        }
        rethrow;
      } on Object {
        // The batch did not arrive. Everything in it goes back to pending and
        // will be resent; the server has seen nothing, and even if it saw
        // some of it, resending is safe.
        for (final op in batch) {
          op.state = OpState.pending;
          outbox.record(op);
        }
        failed += batch.length;
        // Stop rather than hammering a link that is down. The next sync
        // picks up exactly here.
        break;
      }

      final byId = {for (final r in receipts) r.operationId: r};

      for (final op in batch) {
        final r = byId[op.id];
        if (r == null) {
          // Sent, no receipt: a connection dropped mid-response. The server
          // may or may not have applied it, and that is precisely why the
          // operation id is the idempotency key -- resending settles it
          // either way, with no duplicate.
          op.state = OpState.pending;
          outbox.record(op);
          failed += 1;
          continue;
        }

        op.state = r.status;
        op.rejectCode = r.rejectCode;
        op.rejectMessage = r.rejectMessage;
        op.waitingOn = r.waitingOn;
        outbox.record(op);

        switch (r.status) {
          case OpState.accepted:
            accepted += 1;
          case OpState.duplicate:
            duplicate += 1;
          case OpState.waiting:
            waiting += 1;
          case OpState.rejected:
            rejected += 1;
          case OpState.pending:
          case OpState.inFlight:
            break;
        }
        done += 1;
        onProgress?.call(SyncProgress(done, pending.length));
      }
    }

    if (accepted + duplicate > 0 && failed == 0) {
      lastSuccessfulSync = DateTime.now().toUtc();
    }

    return SyncBatchResult(
      submitted: pending.length,
      accepted: accepted,
      duplicate: duplicate,
      waiting: waiting,
      rejected: rejected,
      failed: failed,
    );
  }

  /// Topological order within the outbox, falling back to monotonic order.
  ///
  /// An operation whose dependency is still outstanding must not go first --
  /// the server would park it as WAITING and the device would have to come
  /// back. Ordering here turns a round trip into no round trip. A cycle,
  /// which should be impossible, degrades to monotonic order rather than
  /// hanging.
  static List<PendingOperation> _ordered(List<PendingOperation> ops) {
    final byId = {for (final o in ops) o.id: o};
    final visited = <String>{};
    final result = <PendingOperation>[];

    void visit(PendingOperation op, Set<String> path) {
      if (visited.contains(op.id)) return;
      if (path.contains(op.id)) return; // cycle: leave it to monotonic order
      path.add(op.id);
      for (final dep in op.dependsOn) {
        final d = byId[dep];
        if (d != null) visit(d, path);
      }
      path.remove(op.id);
      if (visited.add(op.id)) result.add(op);
    }

    for (final op in ops) {
      visit(op, <String>{});
    }
    return result;
  }
}
