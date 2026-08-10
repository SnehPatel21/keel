import 'package:flutter/material.dart';
import 'package:keel_core/keel_core.dart';

import 'main.dart' show AppConfig;

/// Capture.
///
/// The one thing this screen must never do is claim more than it knows. It
/// says "Saved on this device" because that is what happened; whether the
/// server has it is the sync ledger's business, and blurring the two is the
/// lie an operator eventually catches.
class CaptureScreen extends StatefulWidget {
  const CaptureScreen({
    super.key,
    required this.config,
    required this.outbox,
    this.onChanged,
  });

  final AppConfig config;
  final Outbox outbox;
  final VoidCallback? onChanged;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _controller = TextEditingController();
  String? _confirmation;
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    final value = double.tryParse(text);

    if (value == null) {
      setState(() {
        _error = 'Enter a number.';
        _confirmation = null;
      });
      return;
    }

    final c = widget.config;
    final now = DateTime.now().toUtc();
    final entryId = UuidV7.generate(at: now);

    widget.outbox.add(
      type: OpType.entrySubmit,
      payload: {
        'entry': {
          'id': entryId,
          'templateVersionId': c.templateVersionId,
          'assetId': c.assetId,
          // Three timestamps, always. This is the one the reading was TRUE
          // at; the server records when it arrived, and keeps both.
          'observedAtUtc': now.toIso8601String(),
          'observedOffsetMin': now.timeZoneOffset.inMinutes,
          'observedTz': 'UTC',
          'enteredBy': c.actorId,
          'enteredByPrintedName': 'Demo Operator',
        },
        'values': [
          {'templateParameterId': c.templateParameterId, 'numValue': value},
        ],
      },
    );

    _controller.clear();
    setState(() {
      _error = null;
      _confirmation = 'Saved on this device. It will sync when there is a '
          'connection.';
    });
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.config;
    final pending = widget.outbox.outstanding.length;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Capture'),
        actions: [
          if (pending > 0)
            Padding(
              padding: const EdgeInsets.only(right: 16),
              child: Center(
                child: Text('$pending waiting',
                    key: const Key('capture-pending-count')),
              ),
            ),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!c.isConfigured)
              Card(
                key: const Key('not-configured'),
                color: Colors.amber.shade50,
                child: const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'No server configured. Readings will still be captured and '
                    'kept on this device — that is the whole point — but they '
                    'cannot sync. Launch through scripts/demo.ps1.',
                  ),
                ),
              ),
            const SizedBox(height: 8),
            Text(c.parameterName,
                style: Theme.of(context).textTheme.titleLarge),
            if (c.unit.isNotEmpty)
              Text('in ${c.unit}',
                  style: Theme.of(context).textTheme.bodySmall),
            const SizedBox(height: 12),
            TextField(
              key: const Key('capture-field'),
              controller: _controller,
              keyboardType:
                  const TextInputType.numberWithOptions(decimal: true),
              style: Theme.of(context).textTheme.headlineMedium,
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                errorText: _error,
                suffixText: c.unit.isEmpty ? null : c.unit,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('capture-submit'),
              onPressed: _submit,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Text('Save', style: TextStyle(fontSize: 18)),
              ),
            ),
            if (_confirmation != null)
              Padding(
                padding: const EdgeInsets.only(top: 20),
                child: Row(
                  children: [
                    const Icon(Icons.save_outlined, color: Colors.green),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(_confirmation!,
                          key: const Key('capture-confirmation')),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 32),
            const Divider(),
            const Padding(
              padding: EdgeInsets.only(top: 12),
              child: Text(
                'Try it: turn off your network, save several readings, then '
                'turn it back on and sync. Nothing is lost, and nothing is '
                'sent twice.',
                style: TextStyle(fontStyle: FontStyle.italic),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
