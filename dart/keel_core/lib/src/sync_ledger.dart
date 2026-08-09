import 'outbox.dart';
import 'sync_engine.dart';

/// One line on the sync ledger screen.
class LedgerItem {
  const LedgerItem({
    required this.operationId,
    required this.type,
    required this.state,
    required this.ageSeconds,
    required this.attempts,
    this.reason,
    this.action,
  });

  final String operationId;
  final OpType type;
  final OpState state;
  final int ageSeconds;
  final int attempts;

  /// Why it is in this state, in words an operator can act on. Never a code
  /// on its own.
  final String? reason;

  /// What they can do about it, when there is something.
  final String? action;
}

/// What the sync ledger screen shows.
///
/// This is a TOP-LEVEL screen, not a settings sub-page. Every competitor's
/// version of this is either absent or a spinner, and "the work being done by
/// users doesn't save" is the complaint that follows. An operator who can see
/// that eleven entries are pending, the oldest is nine hours old, and one was
/// refused because a device registration lapsed, will act on it. One who sees
/// a spinner will not, and will eventually stop trusting the app.
class SyncLedger {
  SyncLedger(this.outbox, this.engine);

  final Outbox outbox;
  final SyncEngine engine;

  /// Beyond this the banner is persistent, not a toast.
  static const staleAfterSeconds = 4 * 3600;

  int get pendingCount => outbox.outstanding.length;
  int get rejectedCount => outbox.rejected.length;
  DateTime? get lastSuccessfulSync => engine.lastSuccessfulSync;

  int oldestPendingSeconds({DateTime? now}) {
    final at = (now ?? DateTime.now()).toUtc();
    final outstanding = outbox.outstanding;
    if (outstanding.isEmpty) return 0;
    final oldest = outstanding
        .map((o) => at.difference(o.createdAtDevice).inSeconds)
        .reduce((a, b) => a > b ? a : b);
    return oldest < 0 ? 0 : oldest;
  }

  /// True when the operator should be told without being asked.
  bool needsAttention({DateTime? now}) =>
      rejectedCount > 0 || oldestPendingSeconds(now: now) >= staleAfterSeconds;

  String? banner({DateTime? now}) {
    if (rejectedCount > 0) {
      return '$rejectedCount item(s) were refused and need attention. '
          'Nothing has been lost.';
    }
    final age = oldestPendingSeconds(now: now);
    if (age >= staleAfterSeconds) {
      final hours = (age / 3600).floor();
      return '$pendingCount item(s) waiting to sync, oldest ${hours}h. '
          'They are saved on this device.';
    }
    return null;
  }

  List<LedgerItem> items({DateTime? now}) {
    final at = (now ?? DateTime.now()).toUtc();
    final all = outbox.all.toList()
      ..sort((a, b) => b.monotonicSeq.compareTo(a.monotonicSeq));

    return all.map((o) {
      final (reason, action) = _explain(o);
      return LedgerItem(
        operationId: o.id,
        type: o.type,
        state: o.state,
        ageSeconds: at.difference(o.createdAtDevice).inSeconds,
        attempts: o.attemptCount,
        reason: reason,
        action: action,
      );
    }).toList();
  }

  /// Plain words, and what to do. A reject code on its own tells an operator
  /// nothing and tells a support engineer everything, which is backwards.
  static (String?, String?) _explain(PendingOperation o) {
    switch (o.state) {
      case OpState.pending:
        return ('Saved on this device, waiting for a connection.', null);
      case OpState.inFlight:
        return ('Sending.', null);
      case OpState.accepted:
        return ('Sent and accepted by the server.', null);
      case OpState.duplicate:
        return ('Already on the server. Nothing was sent twice.', null);
      case OpState.waiting:
        return (
          'Held until ${o.waitingOn.length} earlier item(s) arrive.',
          'No action needed; it will go automatically.'
        );
      case OpState.rejected:
        return (
          o.rejectMessage ?? 'Refused by the server (${o.rejectCode}).',
          _remedy(o.rejectCode)
        );
    }
  }

  static String? _remedy(String? code) => switch (code) {
        'DEVICE_UNKNOWN' =>
          'This device is not registered. Ask a supervisor to register it, '
              'then retry.',
        'DEVICE_QUARANTINED' =>
          'This device has been quarantined. Its data is safe; a supervisor '
              'must clear it.',
        'TEMPLATE_NOT_EFFECTIVE' =>
          'The form used is no longer in force. Re-enter on the current form; '
              'the original is kept.',
        'RESUBMIT_REQUIRED' => 'Open the item and submit it again.',
        _ => null,
      };
}
