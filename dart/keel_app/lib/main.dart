import 'package:flutter/material.dart';
import 'package:keel_core/keel_core.dart';

import 'sync_ledger_screen.dart';

/// The operator app shell.
///
/// Everything that decides whether data survives lives in keel_core, behind
/// interfaces, and is proven by the §C.8 acceptance matrix without a device,
/// a network or a broker. This layer is the face on it.
///
/// Designed for the 55-year-old panel operator, not for the demo: large
/// targets, plain words, and a sync state that is always visible rather than
/// hidden behind a settings page.
void main() {
  final outbox = Outbox(InMemoryOutboxStore(), deviceId: 'unregistered');
  final engine = SyncEngine(outbox, _UnconfiguredTransport());
  runApp(KeelApp(outbox: outbox, engine: engine));
}

class KeelApp extends StatelessWidget {
  const KeelApp({super.key, required this.outbox, required this.engine});

  final Outbox outbox;
  final SyncEngine engine;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Keel',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1B4965)),
        useMaterial3: true,
        // Operators wear gloves. The default 48dp target is the floor, not
        // the goal.
        listTileTheme: const ListTileThemeData(minVerticalPadding: 12),
      ),
      home: HomeShell(outbox: outbox, engine: engine),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.outbox, required this.engine});

  final Outbox outbox;
  final SyncEngine engine;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) {
    final ledger = SyncLedger(widget.outbox, widget.engine);

    return Scaffold(
      body: switch (_tab) {
        0 => CaptureScreen(outbox: widget.outbox, onChanged: () => setState(() {})),
        _ => SyncLedgerScreen(ledger: ledger, engine: widget.engine),
      },
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        destinations: [
          const NavigationDestination(
              icon: Icon(Icons.edit_note), label: 'Capture'),
          NavigationDestination(
            // The pending count is on the tab itself. An operator should
            // never have to go looking to find out whether their shift's
            // work has left the device.
            icon: Badge(
              isLabelVisible: ledger.pendingCount > 0,
              label: Text('${ledger.pendingCount}'),
              child: const Icon(Icons.sync),
            ),
            label: 'Sync',
          ),
        ],
      ),
    );
  }
}

/// A deliberately minimal capture screen: enough to put real operations into
/// the outbox so the ledger has something to show.
class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key, required this.outbox, this.onChanged});

  final Outbox outbox;
  final VoidCallback? onChanged;

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen> {
  final _controller = TextEditingController();
  String? _confirmation;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    if (text.isEmpty) return;

    widget.outbox.add(
      type: OpType.entrySubmit,
      payload: {'value': text},
    );
    _controller.clear();

    // The message says SAVED, not SENT. Those are different things, and a
    // system that blurs them is one an operator eventually catches lying.
    setState(() => _confirmation = 'Saved on this device. It will sync when '
        'there is a connection.');
    widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Capture')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              key: const Key('capture-field'),
              controller: _controller,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: Theme.of(context).textTheme.headlineMedium,
              decoration: const InputDecoration(
                labelText: 'Reading',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            FilledButton(
              key: const Key('capture-submit'),
              onPressed: _submit,
              child: const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('Save'),
              ),
            ),
            if (_confirmation != null)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text(_confirmation!, key: const Key('capture-confirmation')),
              ),
          ],
        ),
      ),
    );
  }
}

/// Until a server URL is configured, sync fails loudly rather than pretending.
class _UnconfiguredTransport implements SyncTransport {
  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    throw StateError('No server configured. Sign in to set one.');
  }
}
