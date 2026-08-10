// A real device, driven from the command line, for scripts/api-e2e.ps1.
//
// This is the whole point of the exercise: the outbox, the sync engine and
// the HTTP transport running as an actual client against an actual server
// against an actual database. Everything up to now has been proven against
// fakes -- correctly, because a fake can drop a connection at a moment a real
// network cannot -- but a fake cannot prove the wire format is right.
//
//   dart tool/sync_client.dart <base-url> <token> <device-id> <command> [args]
//
// Commands:
//   capture <n>            append n operations to the outbox, do not sync
//   sync                   drain the outbox
//   status                 print the ledger as JSON
//   replay                 mark everything unsettled and sync again

import 'dart:convert';
import 'dart:io';

import 'package:keel_core/keel_core.dart';

Future<void> main(List<String> args) async {
  // exitCode, not `return`. A Dart main that returns an int does NOT set the
  // process exit code -- the value is discarded and the process exits 0. A
  // script that checks $LASTEXITCODE would then read every failure as a
  // success, which is exactly how api-e2e.ps1 reported a refused sync as
  // having worked.
  exitCode = await _run(args);
}

Future<int> _run(List<String> args) async {
  if (args.length < 4) {
    stderr.writeln('usage: sync_client <base-url> <token> <device-id> '
        '<capture N|sync|status|replay>');
    return 2;
  }

  final baseUrl = args[0];
  final token = args[1];
  final deviceId = args[2];
  final command = args[3];

  final statePath = Platform.environment['KEEL_OUTBOX'] ?? 'keel-outbox.jsonl';
  final outbox = Outbox(FileOutboxStore(statePath), deviceId: deviceId);

  final transport = HttpSyncTransport(
    baseUrl: baseUrl,
    token: token,
    deviceId: deviceId,
    appVersion: 'e2e/0.1.0',
  );
  final engine = SyncEngine(outbox, transport, batchSize: 100);

  try {
    switch (command) {
      case 'capture':
        // A real ENTRY_SUBMIT payload, the shape keel.apply_operation()
        // expects. The point of this client is to prove the wire format,
        // so sending a shape the server merely tolerates would prove less
        // than nothing.
        final n = int.parse(args[4]);
        final env = Platform.environment;
        final templateVersionId = env['KEEL_TEMPLATE_VERSION_ID'] ?? '';
        final assetId = env['KEEL_ASSET_ID'] ?? '';
        final templateParameterId = env['KEEL_TEMPLATE_PARAMETER_ID'] ?? '';
        final enteredBy = env['KEEL_ACTOR_ID'] ?? '';
        final base = DateTime.utc(2026, 8, 1, 6);

        for (var i = 0; i < n; i++) {
          final entryId = UuidV7.generate(at: base.add(Duration(minutes: i)));
          final observed = base.add(Duration(minutes: i));
          outbox.add(
            type: OpType.entrySubmit,
            payload: {
              'entry': {
                'id': entryId,
                'templateVersionId': templateVersionId,
                'assetId': assetId,
                'observedAtUtc': observed.toIso8601String(),
                'observedOffsetMin': 330,
                'observedTz': 'Asia/Kolkata',
                'enteredBy': enteredBy,
                'enteredByPrintedName': 'E2E Operator',
              },
              'values': [
                {
                  'templateParameterId': templateParameterId,
                  'numValue': 9.0 + (i % 20) / 10.0,
                }
              ],
            },
          );
        }
        stdout.writeln(jsonEncode({'captured': n, 'pending': outbox.outstanding.length}));

      case 'sync':
        final r = await engine.sync();
        stdout.writeln(jsonEncode({
          'submitted': r.submitted,
          'accepted': r.accepted,
          'duplicate': r.duplicate,
          'waiting': r.waiting,
          'rejected': r.rejected,
          'failed': r.failed,
          'pending': outbox.outstanding.length,
        }));

      case 'replay':
        // Every operation goes back to pending and is sent again: a device
        // restored from a backup, or one that crashed mid-acknowledge. The
        // server must apply nothing twice.
        for (final op in outbox.all) {
          op.state = OpState.pending;
          outbox.record(op);
        }
        final r = await engine.sync();
        stdout.writeln(jsonEncode({
          'submitted': r.submitted,
          'accepted': r.accepted,
          'duplicate': r.duplicate,
          'rejected': r.rejected,
        }));

      case 'status':
        final ledger = SyncLedger(outbox, engine);
        stdout.writeln(jsonEncode({
          'pending': ledger.pendingCount,
          'rejected': ledger.rejectedCount,
          'oldestSeconds': ledger.oldestPendingSeconds(),
          'banner': ledger.banner(),
          'items': [
            for (final i in ledger.items().take(5))
              {'state': i.state.name, 'reason': i.reason, 'action': i.action}
          ],
        }));

      default:
        stderr.writeln('unknown command: $command');
        return 2;
    }
    return 0;
  } on SyncAuthException catch (e) {
    stdout.writeln(jsonEncode({'error': 'AUTH', 'message': e.message}));
    return 4;
  } on SyncServerException catch (e) {
    stdout.writeln(jsonEncode({'error': 'SERVER', 'message': e.message}));
    return 5;
  } finally {
    transport.close();
  }
}
