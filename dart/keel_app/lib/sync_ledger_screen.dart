import 'package:flutter/material.dart';
import 'package:keel_core/keel_core.dart';

/// The sync ledger.
///
/// A TOP-LEVEL screen, not a settings sub-page. Every incumbent's version of
/// this is either absent or a spinner, and "the work being done by users
/// doesn't save" is the complaint that follows. An operator who can see that
/// eleven entries are pending, the oldest is nine hours old, and one was
/// refused because the device registration lapsed, will act on it. One who
/// sees a spinner will not, and will eventually stop trusting the app.
///
/// Every state says what it means in words and, where there is one, what to
/// do about it. A reject code on its own tells an operator nothing and tells
/// a support engineer everything, which is backwards.
class SyncLedgerScreen extends StatefulWidget {
  const SyncLedgerScreen({
    super.key,
    required this.ledger,
    required this.engine,
    this.now,
    this.onChanged,
  });

  final SyncLedger ledger;
  final SyncEngine engine;

  /// Lets the shell repaint the pending badge after a sync.
  final VoidCallback? onChanged;

  /// Injected in tests so "nine hours old" is a fact and not a race.
  final DateTime? now;

  @override
  State<SyncLedgerScreen> createState() => _SyncLedgerScreenState();
}

class _SyncLedgerScreenState extends State<SyncLedgerScreen> {
  bool _syncing = false;
  String? _lastResult;

  Future<void> _syncNow() async {
    setState(() => _syncing = true);
    try {
      final r = await widget.engine.sync();
      setState(() => _lastResult = r.failed > 0
          ? 'No connection. ${r.failed} item(s) still waiting — nothing lost.'
          : '${r.accepted} sent, ${r.duplicate} already there, '
              '${r.rejected} refused.');
    } on Object catch (e) {
      setState(() => _lastResult = 'Sync could not start: $e');
    } finally {
      if (mounted) setState(() => _syncing = false);
      widget.onChanged?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = widget.ledger;
    final banner = l.banner(now: widget.now);
    final items = l.items(now: widget.now);

    return Scaffold(
      appBar: AppBar(title: const Text('Sync ledger')),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (banner != null)
            MaterialBanner(
              key: const Key('sync-banner'),
              backgroundColor: l.rejectedCount > 0
                  ? Colors.red.shade50
                  : Colors.amber.shade50,
              leading: Icon(l.rejectedCount > 0
                  ? Icons.error_outline
                  : Icons.cloud_off_outlined),
              content: Text(banner),
              actions: const [SizedBox.shrink()],
            ),
          _Summary(
            pending: l.pendingCount,
            rejected: l.rejectedCount,
            oldestSeconds: l.oldestPendingSeconds(now: widget.now),
            lastSync: l.lastSuccessfulSync,
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: FilledButton.icon(
              key: const Key('sync-now'),
              onPressed: _syncing ? null : _syncNow,
              icon: _syncing
                  ? const SizedBox(
                      width: 16, height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.sync),
              label: Text(_syncing ? 'Syncing…' : 'Sync now'),
            ),
          ),
          if (_lastResult != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(_lastResult!, key: const Key('sync-result')),
            ),
          const Divider(height: 24),
          Expanded(
            child: items.isEmpty
                ? const Center(
                    key: Key('ledger-empty'),
                    child: Text('Nothing waiting. Everything is on the server.'))
                : ListView.separated(
                    key: const Key('ledger-list'),
                    itemCount: items.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, i) => _LedgerTile(item: items[i]),
                  ),
          ),
        ],
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary({
    required this.pending,
    required this.rejected,
    required this.oldestSeconds,
    required this.lastSync,
  });

  final int pending;
  final int rejected;
  final int oldestSeconds;
  final DateTime? lastSync;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          _Stat(key: const Key('stat-pending'), label: 'Waiting', value: '$pending'),
          _Stat(
              key: const Key('stat-oldest'),
              label: 'Oldest',
              value: formatAge(oldestSeconds)),
          _Stat(
              key: const Key('stat-rejected'),
              label: 'Refused',
              value: '$rejected',
              emphasis: rejected > 0),
          _Stat(
              key: const Key('stat-last-sync'),
              label: 'Last sync',
              value: lastSync == null ? 'never' : formatAgeFrom(lastSync!)),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({
    super.key,
    required this.label,
    required this.value,
    this.emphasis = false,
  });

  final String label;
  final String value;
  final bool emphasis;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(value,
            style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                color: emphasis ? Colors.red.shade700 : null,
                fontWeight: emphasis ? FontWeight.bold : null)),
        Text(label, style: Theme.of(context).textTheme.bodySmall),
      ],
    );
  }
}

class _LedgerTile extends StatelessWidget {
  const _LedgerTile({required this.item});

  final LedgerItem item;

  @override
  Widget build(BuildContext context) {
    final (icon, colour) = switch (item.state) {
      OpState.accepted => (Icons.check_circle_outline, Colors.green),
      OpState.duplicate => (Icons.done_all, Colors.green),
      OpState.rejected => (Icons.error_outline, Colors.red),
      OpState.waiting => (Icons.hourglass_empty, Colors.orange),
      OpState.inFlight => (Icons.upload_outlined, Colors.blue),
      OpState.pending => (Icons.schedule, Colors.grey),
    };

    return ListTile(
      leading: Icon(icon, color: colour),
      title: Text(_describe(item.type)),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (item.reason != null) Text(item.reason!),
          if (item.action != null)
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Text(item.action!,
                  style: TextStyle(
                      color: Colors.blue.shade800,
                      fontWeight: FontWeight.w500)),
            ),
        ],
      ),
      trailing: Text(formatAge(item.ageSeconds),
          style: Theme.of(context).textTheme.bodySmall),
      isThreeLine: item.action != null,
    );
  }

  static String _describe(OpType t) => switch (t) {
        OpType.entryDraftSave => 'Draft saved',
        OpType.entrySubmit => 'Entry submitted',
        OpType.entryCorrect => 'Correction',
        OpType.signatureApply => 'Signature',
        OpType.attachmentRef => 'Photo',
        OpType.handoverItemAck => 'Handover item acknowledged',
        OpType.roundStart => 'Round started',
        OpType.roundAbandon => 'Round abandoned',
      };
}

String formatAge(int seconds) {
  if (seconds < 60) return '${seconds}s';
  if (seconds < 3600) return '${(seconds / 60).floor()}m';
  if (seconds < 86400) return '${(seconds / 3600).floor()}h';
  return '${(seconds / 86400).floor()}d';
}

String formatAgeFrom(DateTime t) =>
    formatAge(DateTime.now().toUtc().difference(t).inSeconds);
