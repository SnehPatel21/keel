import 'dart:io';

import 'package:flutter/material.dart';
import 'package:keel_core/keel_core.dart';

import 'sqlite_outbox_store.dart';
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
  // Until the device is enrolled there is no key, no server and no device
  // id, so nothing is persisted. Enrolment calls [bootstrap] with a
  // directory from the platform and a key from the keystore.
  final outbox = Outbox(InMemoryOutboxStore(), deviceId: 'unregistered');
  final engine = SyncEngine(outbox, _UnconfiguredTransport());
  runApp(KeelApp(outbox: outbox, engine: engine));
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
