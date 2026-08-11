import 'package:flutter/material.dart';
import 'package:keel_core/keel_core.dart';

import 'capture_screen.dart';
import 'platform_store.dart';
import 'sync_ledger_screen.dart';

/// The operator app.
///
/// Everything that decides whether data survives lives in keel_core, behind
/// interfaces, and is proven by the §C.8 acceptance matrix without a device,
/// a network or a broker. This layer is the face on it.
///
/// Designed for the 55-year-old panel operator, not for the demo: large
/// targets, plain words, and a sync state that is always visible rather than
/// hidden behind a settings page.
///
/// Configured at launch by scripts/demo.ps1, which registers a device, issues
/// it a token and passes both in:
///
///   flutter run -d chrome
///     --dart-define=KEEL_SERVER=http://127.0.0.1:5199
///     --dart-define=KEEL_TOKEN=...
///     --dart-define=KEEL_DEVICE_ID=...
Future<void> main() async {
  // Opening the store needs a platform directory, which needs the bindings up
  // before any plugin is called.
  WidgetsFlutterBinding.ensureInitialized();

  const server = String.fromEnvironment('KEEL_SERVER');
  const token = String.fromEnvironment('KEEL_TOKEN');
  const deviceId = String.fromEnvironment('KEEL_DEVICE_ID');

  final config = AppConfig(
    serverUrl: server,
    token: token,
    deviceId: deviceId.isEmpty ? 'unregistered' : deviceId,
    templateVersionId: const String.fromEnvironment('KEEL_TEMPLATE_VERSION_ID'),
    assetId: const String.fromEnvironment('KEEL_ASSET_ID'),
    templateParameterId:
        const String.fromEnvironment('KEEL_TEMPLATE_PARAMETER_ID'),
    actorId: const String.fromEnvironment('KEEL_ACTOR_ID'),
    parameterName: const String.fromEnvironment('KEEL_PARAMETER_NAME',
        defaultValue: 'Reading'),
    unit: const String.fromEnvironment('KEEL_UNIT', defaultValue: ''),
  );

  runApp(KeelApp(config: config, store: await openOutboxStore()));
}

class AppConfig {
  const AppConfig({
    required this.serverUrl,
    required this.token,
    required this.deviceId,
    this.templateVersionId = '',
    this.assetId = '',
    this.templateParameterId = '',
    this.actorId = '',
    this.parameterName = 'Reading',
    this.unit = '',
  });

  final String serverUrl;
  final String token;
  final String deviceId;
  final String templateVersionId;
  final String assetId;
  final String templateParameterId;
  final String actorId;
  final String parameterName;
  final String unit;

  bool get isConfigured =>
      serverUrl.isNotEmpty && token.isNotEmpty && templateVersionId.isNotEmpty;
}

class KeelApp extends StatelessWidget {
  KeelApp({super.key, required this.config, required OutboxStore store})
      : outbox = Outbox(store, deviceId: config.deviceId) {
    engine = SyncEngine(
      outbox,
      config.isConfigured
          ? HttpSyncTransport(
              baseUrl: config.serverUrl,
              token: config.token,
              deviceId: config.deviceId,
              appVersion: 'keel_app/0.1.0',
            )
          : _UnconfiguredTransport(),
      batchSize: 100,
    );
  }

  final AppConfig config;
  final Outbox outbox;
  late final SyncEngine engine;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Keel',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1B4965)),
        useMaterial3: true,
        // Operators wear gloves. The default 48dp target is the floor, not
        // the goal.
        listTileTheme: const ListTileThemeData(minVerticalPadding: 12),
      ),
      home: HomeShell(config: config, outbox: outbox, engine: engine),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({
    super.key,
    required this.config,
    required this.outbox,
    required this.engine,
  });

  final AppConfig config;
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
        0 => CaptureScreen(
            config: widget.config,
            outbox: widget.outbox,
            onChanged: () => setState(() {}),
          ),
        _ => SyncLedgerScreen(
            ledger: ledger,
            engine: widget.engine,
            onChanged: () => setState(() {}),
          ),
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
            key: const Key('nav-sync'),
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

/// Until a server is configured, sync fails loudly rather than pretending.
class _UnconfiguredTransport implements SyncTransport {
  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    throw StateError(
        'No server configured. Launch through scripts/demo.ps1, which '
        'registers a device and passes its address and token in.');
  }
}
