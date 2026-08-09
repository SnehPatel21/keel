import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:keel_core/keel_core.dart';
import 'package:keel_app/main.dart';
import 'package:keel_app/sync_ledger_screen.dart';

/// Widget tests for the shell.
///
/// What is being checked is not that it renders — it is that it tells the
/// operator the truth. "Saved" and "sent" are different things, and a screen
/// that blurs them is one an operator eventually catches lying.

class _OkServer implements SyncTransport {
  final applied = <String>{};
  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    return batch
        .map((o) => Receipt(
            operationId: o.id,
            status: applied.add(o.id) ? OpState.accepted : OpState.duplicate))
        .toList();
  }
}

class _DeadServer implements SyncTransport {
  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async =>
      throw StateError('no route to host');
}

Outbox _outbox() => Outbox(InMemoryOutboxStore(), deviceId: 'test-device');

Widget _ledgerApp(Outbox box, SyncEngine engine, {DateTime? now}) => MaterialApp(
      home: SyncLedgerScreen(
          ledger: SyncLedger(box, engine), engine: engine, now: now),
    );

void main() {
  testWidgets('an empty ledger says so plainly', (tester) async {
    final box = _outbox();
    await tester.pumpWidget(_ledgerApp(box, SyncEngine(box, _OkServer())));

    expect(find.byKey(const Key('ledger-empty')), findsOneWidget);
    expect(find.text('Nothing waiting. Everything is on the server.'),
        findsOneWidget);
  });

  testWidgets('pending work is counted and aged on the summary', (tester) async {
    final now = DateTime.utc(2026, 8, 10, 12);
    final box = _outbox();
    box.add(
        type: OpType.entrySubmit,
        payload: {'v': 1},
        at: now.subtract(const Duration(hours: 9)));
    box.add(
        type: OpType.entrySubmit,
        payload: {'v': 2},
        at: now.subtract(const Duration(minutes: 5)));

    await tester
        .pumpWidget(_ledgerApp(box, SyncEngine(box, _OkServer()), now: now));

    expect(
        find.descendant(
            of: find.byKey(const Key('stat-pending')), matching: find.text('2')),
        findsOneWidget);
    expect(
        find.descendant(
            of: find.byKey(const Key('stat-oldest')), matching: find.text('9h')),
        findsOneWidget);
  });

  testWidgets('work older than the threshold raises a persistent banner',
      (tester) async {
    final now = DateTime.utc(2026, 8, 10, 12);
    final box = _outbox();
    box.add(
        type: OpType.entrySubmit,
        payload: {'v': 1},
        at: now.subtract(const Duration(hours: 9)));

    await tester
        .pumpWidget(_ledgerApp(box, SyncEngine(box, _OkServer()), now: now));

    expect(find.byKey(const Key('sync-banner')), findsOneWidget);
    // The reassurance matters as much as the warning.
    expect(find.textContaining('saved on this device'), findsOneWidget);
  });

  testWidgets('a refused item is shown with a reason and what to do about it',
      (tester) async {
    final now = DateTime.utc(2026, 8, 10, 12);
    final box = _outbox();
    final op = box.add(type: OpType.entrySubmit, payload: {'v': 1}, at: now);
    op.state = OpState.rejected;
    op.rejectCode = 'DEVICE_UNKNOWN';
    op.rejectMessage = 'This device is not registered.';
    box.record(op);

    await tester
        .pumpWidget(_ledgerApp(box, SyncEngine(box, _OkServer()), now: now));

    expect(find.text('This device is not registered.'), findsOneWidget);
    expect(find.textContaining('Ask a supervisor to register it'), findsOneWidget);
    expect(find.textContaining('Nothing has been lost'), findsOneWidget);
  });

  testWidgets('sync now reports what happened, in words', (tester) async {
    final box = _outbox();
    box.add(type: OpType.entrySubmit, payload: {'v': 1});
    box.add(type: OpType.entrySubmit, payload: {'v': 2});

    final engine = SyncEngine(box, _OkServer());
    await tester.pumpWidget(_ledgerApp(box, engine));

    await tester.tap(find.byKey(const Key('sync-now')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('sync-result')), findsOneWidget);
    expect(find.textContaining('2 sent'), findsOneWidget);
    expect(find.byKey(const Key('ledger-empty')), findsNothing);
  });

  testWidgets('a dead link says nothing was lost, and nothing was',
      (tester) async {
    final box = _outbox();
    box.add(type: OpType.entrySubmit, payload: {'v': 1});

    final engine = SyncEngine(box, _DeadServer());
    await tester.pumpWidget(_ledgerApp(box, engine));

    await tester.tap(find.byKey(const Key('sync-now')));
    await tester.pumpAndSettle();

    expect(find.textContaining('nothing lost'), findsOneWidget);
    expect(box.outstanding, hasLength(1));
  });

  testWidgets('capture says SAVED, not SENT', (tester) async {
    // The distinction the whole offline story rests on. A confirmation that
    // says "sent" when the device has no connection is the lie that costs
    // the operator's trust the first time they check.
    final box = _outbox();
    await tester.pumpWidget(MaterialApp(home: CaptureScreen(outbox: box)));

    await tester.enterText(find.byKey(const Key('capture-field')), '9.8');
    await tester.tap(find.byKey(const Key('capture-submit')));
    await tester.pump();

    expect(find.byKey(const Key('capture-confirmation')), findsOneWidget);
    expect(find.textContaining('Saved on this device'), findsOneWidget);
    expect(find.textContaining('sent'), findsNothing);
    expect(box.outstanding, hasLength(1));
  });

  testWidgets('the pending count is on the tab, not hidden in a settings page',
      (tester) async {
    final box = _outbox();
    final engine = SyncEngine(box, _OkServer());
    await tester.pumpWidget(KeelApp(outbox: box, engine: engine));

    expect(find.byType(Badge), findsOneWidget);

    await tester.enterText(find.byKey(const Key('capture-field')), '9.8');
    await tester.tap(find.byKey(const Key('capture-submit')));
    await tester.pumpAndSettle();

    // One item captured; the badge now carries it.
    expect(
        find.descendant(of: find.byType(Badge), matching: find.text('1')),
        findsOneWidget);
  });

  testWidgets('the ledger is reachable in one tap from anywhere',
      (tester) async {
    final box = _outbox();
    await tester.pumpWidget(
        KeelApp(outbox: box, engine: SyncEngine(box, _OkServer())));

    await tester.tap(find.text('Sync'));
    await tester.pumpAndSettle();

    expect(find.text('Sync ledger'), findsOneWidget);
  });
}
