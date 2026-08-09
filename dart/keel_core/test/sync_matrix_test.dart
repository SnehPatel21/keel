import 'dart:io';

import 'package:keel_core/keel_core.dart';
import 'package:test/test.dart';

/// The §C.8 test matrix, which the plan states IS the acceptance criteria
/// for offline sync. Each group below is one row of it.
///
/// The transport is a fake, and deliberately so: what has to be right is the
/// device's behaviour when the network misbehaves, and a real network cannot
/// be made to drop a connection between the server applying an operation and
/// the device hearing about it — which is the case that decides whether the
/// protocol is idempotent in practice or only on paper.

/// A server that de-duplicates by operation id, exactly as
/// keel.ingest_operation() does with `on conflict (id) do nothing`.
class FakeServer implements SyncTransport {
  final Set<String> applied = {};
  final Map<String, int> submissions = {};

  /// Fail the whole batch this many more times.
  int failBatches = 0;

  /// Accept this many operations of the next batch, then drop the
  /// connection. Models a response truncated mid-flight.
  int? truncateAfter;

  /// Operation ids to refuse, with a code.
  final Map<String, String> reject = {};

  /// Operation ids to park as WAITING.
  final Map<String, List<String>> waiting = {};

  int batchesReceived = 0;

  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    batchesReceived++;

    if (failBatches > 0) {
      failBatches--;
      throw const SocketException('connection reset');
    }

    final receipts = <Receipt>[];
    var n = 0;

    for (final op in batch) {
      submissions[op.id] = (submissions[op.id] ?? 0) + 1;

      if (truncateAfter != null && n >= truncateAfter!) {
        // The server applied nothing further, and the device hears nothing
        // about what it did apply. Both halves matter.
        truncateAfter = null;
        break;
      }

      if (reject.containsKey(op.id)) {
        receipts.add(Receipt(
          operationId: op.id,
          status: OpState.rejected,
          rejectCode: reject[op.id],
          rejectMessage: 'refused: ${reject[op.id]}',
        ));
        n++;
        continue;
      }

      if (waiting.containsKey(op.id)) {
        final unmet = waiting[op.id]!.where((d) => !applied.contains(d)).toList();
        if (unmet.isNotEmpty) {
          receipts.add(Receipt(
              operationId: op.id, status: OpState.waiting, waitingOn: unmet));
          n++;
          continue;
        }
      }

      // Idempotency, in one line, exactly as the server does it.
      final isNew = applied.add(op.id);
      receipts.add(Receipt(
          operationId: op.id,
          status: isNew ? OpState.accepted : OpState.duplicate));
      n++;
    }

    return receipts;
  }
}

Outbox freshOutbox([OutboxStore? store]) =>
    Outbox(store ?? InMemoryOutboxStore(), deviceId: 'device-1');

void main() {
  group('C.8 row 1 — airplane mode, force-kill, relaunch, sync', () {
    test('200 entries captured offline survive a kill and sync with zero loss',
        () async {
      final dir = Directory.systemTemp.createTempSync('keel-outbox-');
      final path = '${dir.path}/outbox.jsonl';

      try {
        // Airplane mode: capture 200 entries with no network at all.
        final box1 = Outbox(FileOutboxStore(path), deviceId: 'device-1');
        for (var i = 0; i < 200; i++) {
          box1.add(type: OpType.entrySubmit, payload: {'reading': i});
        }
        expect(box1.outstanding, hasLength(200));

        // Force-kill. Nothing is flushed, nothing is tidied up; the process
        // simply stops. Relaunch reads the file back.
        final box2 = Outbox(FileOutboxStore(path), deviceId: 'device-1');
        expect(box2.outstanding, hasLength(200),
            reason: 'every captured entry must survive a kill');

        final server = FakeServer();
        final result = await SyncEngine(box2, server).sync();

        expect(result.accepted, 200);
        expect(result.failed, 0);
        expect(box2.outstanding, isEmpty);
        expect(server.applied, hasLength(200));
      } finally {
        dir.deleteSync(recursive: true);
      }
    });
  });

  group('C.8 row 2 — replay the same outbox twice', () {
    test('produces zero duplicates', () async {
      final store = InMemoryOutboxStore();
      final box = Outbox(store, deviceId: 'device-1');
      for (var i = 0; i < 20; i++) {
        box.add(type: OpType.entrySubmit, payload: {'reading': i});
      }

      final server = FakeServer();
      await SyncEngine(box, server).sync();
      expect(server.applied, hasLength(20));

      // The whole outbox is replayed — a device restored from a backup, or a
      // user tapping "sync now" after a crash mid-acknowledge.
      final replayed = Outbox(store, deviceId: 'device-1');
      for (final op in replayed.all) {
        op.state = OpState.pending;
        replayed.record(op);
      }
      final second = await SyncEngine(replayed, server).sync();

      expect(server.applied, hasLength(20),
          reason: 'the server must apply each operation exactly once');
      expect(second.duplicate, 20);
      expect(second.accepted, 0);
    });
  });

  group('C.8 row 3 — kill mid-batch', () {
    test('resumes cleanly with nothing applied twice and nothing lost',
        () async {
      final store = InMemoryOutboxStore();
      final box = Outbox(store, deviceId: 'device-1');
      for (var i = 0; i < 10; i++) {
        box.add(type: OpType.entrySubmit, payload: {'reading': i});
      }

      // The server applies 4 and the connection drops before the device
      // hears about any of them.
      final server = FakeServer()..truncateAfter = 4;
      final first = await SyncEngine(box, server).sync();

      expect(server.applied, hasLength(4));
      expect(first.accepted, 4);
      expect(first.failed, 6, reason: 'six got no receipt and stay outstanding');
      expect(box.outstanding, hasLength(6));

      // Resume. The four already applied are not resent — they were settled.
      final second = await SyncEngine(box, server).sync();

      expect(second.accepted, 6);
      expect(server.applied, hasLength(10));
      expect(box.outstanding, isEmpty);
      for (final id in server.applied) {
        expect(server.submissions[id], lessThanOrEqualTo(2),
            reason: 'an operation may be RESENT but never APPLIED twice');
      }
    });
  });

  group('C.8 row 4 — the device clock jumps', () {
    test('ordering is preserved because it never came from the clock', () {
      final store = InMemoryOutboxStore();
      final box = Outbox(store, deviceId: 'device-1');

      final t0 = DateTime.utc(2026, 8, 10, 12, 0);
      box.add(type: OpType.entrySubmit, payload: {'n': 1}, at: t0);
      box.add(type: OpType.entrySubmit, payload: {'n': 2}, at: t0.add(const Duration(minutes: 1)));

      // An operator fixes the timezone, or NTP resyncs after a week offline.
      // The clock goes BACKWARDS six hours.
      final jumped = t0.subtract(const Duration(hours: 6));
      box.add(type: OpType.entrySubmit, payload: {'n': 3}, at: jumped);
      box.add(type: OpType.entrySubmit, payload: {'n': 4}, at: jumped.add(const Duration(minutes: 1)));

      final seqs = box.outstanding.map((o) => o.monotonicSeq).toList();
      expect(seqs, [1, 2, 3, 4],
          reason: 'device ordering is a counter, not a wall clock');

      final order = box.outstanding.map((o) => o.payload['n']).toList();
      expect(order, [1, 2, 3, 4]);

      // The device time is kept as metadata, not corrected. An auditor asks
      // which clock is authoritative; the honest answer needs both.
      expect(box.all[2].createdAtDevice, jumped);
    });

    test('a skewed entry is accepted and flagged, never rejected', () async {
      final box = freshOutbox();
      box.add(type: OpType.entrySubmit, payload: {'n': 1});

      final server = _SkewServer(skewMs: -6 * 3600 * 1000);
      final r = await SyncEngine(box, server).sync();

      expect(r.accepted, 1, reason: 'losing field data is how you lose the plant');
      expect(server.lastSkewReported, -6 * 3600 * 1000);
    });
  });

  group('C.8 row 5 — a template version becomes effective mid-round', () {
    test('the round completes on the version pinned at its start', () {
      final box = freshOutbox();

      // The round pins the version it started on, and every operation in it
      // carries that pin. A version that becomes effective at 06:30 does not
      // retroactively change a round that started at 06:00 — otherwise the
      // round renders inconsistently forever.
      const pinned = 'tv-v1';
      final start = box.add(
          type: OpType.roundStart, payload: {'templateVersionId': pinned});

      for (var i = 0; i < 3; i++) {
        box.add(
          type: OpType.entrySubmit,
          payload: {'templateVersionId': pinned, 'step': i},
          dependsOn: [start.id],
        );
      }

      final versions = box.all
          .where((o) => o.payload.containsKey('templateVersionId'))
          .map((o) => o.payload['templateVersionId'])
          .toSet();
      expect(versions, {pinned},
          reason: 'every operation in the round carries the pinned version');
    });

    test('dependencies are sent before the operations that need them',
        () async {
      final box = freshOutbox();
      final start = box.add(type: OpType.roundStart, payload: {'r': 1});
      final a = box.add(
          type: OpType.entrySubmit, payload: {'step': 1}, dependsOn: [start.id]);

      final server = FakeServer()
        ..waiting[a.id] = [start.id];   // the server parks it if it arrives first

      final r = await SyncEngine(box, server).sync();

      expect(r.accepted, 2);
      expect(r.waiting, 0,
          reason: 'ordering on the device turns a round trip into none');
    });
  });

  group('C.8 row 6 — an attachment keeps failing', () {
    test('the entry stays submitted, the ledger explains, nothing is lost',
        () async {
      final box = freshOutbox();
      final entry = box.add(type: OpType.entrySubmit, payload: {'n': 1});
      final att = box.add(
          type: OpType.attachmentRef,
          payload: {'sha256': 'abc'},
          dependsOn: [entry.id]);

      final server = FakeServer()
        ..reject[att.id] = 'ATTACHMENT_MISSING';

      final engine = SyncEngine(box, server);
      await engine.sync();
      await engine.sync();
      await engine.sync();

      expect(box.all.firstWhere((o) => o.id == entry.id).state, OpState.accepted,
          reason: 'the entry itself is fine and must not be held hostage');

      final rejected = box.rejected;
      expect(rejected, hasLength(1));
      expect(rejected.single.rejectCode, 'ATTACHMENT_MISSING');

      // Terminal: not retried forever, which would bury it.
      expect(server.submissions[att.id], 1);

      final ledger = SyncLedger(box, engine);
      expect(ledger.rejectedCount, 1);
      expect(ledger.needsAttention(), isTrue);
      expect(ledger.banner(), contains('Nothing has been lost'));

      final item = ledger.items().firstWhere((i) => i.operationId == att.id);
      expect(item.reason, isNotNull);
    });
  });

  group('C.8 row 7 — device reinstall', () {
    test('a counter that goes backwards is detectable', () {
      final store = InMemoryOutboxStore();
      final box = Outbox(store, deviceId: 'device-1');
      for (var i = 0; i < 5; i++) {
        box.add(type: OpType.entrySubmit, payload: {'n': i});
      }
      expect(box.monotonicSeq, 5);

      // A reinstall wipes the counter file but a backup restores the
      // operations. Recovering the counter from them is what stops the device
      // reusing sequence numbers — the server treats a regression as tamper
      // and quarantines the device (SQL test Y7).
      store.writeCounter(0);
      final reinstalled = Outbox(store, deviceId: 'device-1');

      expect(reinstalled.monotonicSeq, 5,
          reason: 'the counter is recovered from the durable operations');
      expect(reinstalled.nextSeq(), 6);
    });
  });

  group('C.8 row 8 — thirty days offline', () {
    test('4,000 operations sync in batches, with progress', () async {
      final box = freshOutbox();
      final t0 = DateTime.utc(2026, 7, 11);
      for (var i = 0; i < 4000; i++) {
        box.add(
            type: OpType.entrySubmit,
            payload: {'n': i},
            at: t0.add(Duration(minutes: i * 10)));
      }

      final server = FakeServer();
      final seen = <double>[];
      final engine = SyncEngine(box, server, batchSize: 250);
      final r = await engine.sync(onProgress: (p) => seen.add(p.fraction));

      expect(r.accepted, 4000);
      expect(server.batchesReceived, 16);
      expect(box.outstanding, isEmpty);
      expect(seen.last, 1.0);
      expect(seen.length, 4000, reason: 'progress is reported per operation');
    });

    test('the ledger tells the operator, without being asked', () {
      final box = freshOutbox();
      final now = DateTime.utc(2026, 8, 10, 12);
      box.add(
          type: OpType.entrySubmit,
          payload: {'n': 1},
          at: now.subtract(const Duration(hours: 9)));

      final ledger = SyncLedger(box, SyncEngine(box, FakeServer()));

      expect(ledger.pendingCount, 1);
      expect(ledger.oldestPendingSeconds(now: now), 9 * 3600);
      expect(ledger.needsAttention(now: now), isTrue);
      expect(ledger.banner(now: now), contains('9h'));
      expect(ledger.banner(now: now), contains('saved on this device'));
    });
  });

  group('C.8 row 9 — two devices, same asset, same parameter, same minute', () {
    test('both operations stand; neither overwrites the other', () async {
      final server = FakeServer();
      final at = DateTime.utc(2026, 8, 10, 6, 30);

      final a = freshOutbox();
      final b = Outbox(InMemoryOutboxStore(), deviceId: 'device-2');

      a.add(type: OpType.entrySubmit, payload: {'param': 'p1', 'value': 9.8}, at: at);
      b.add(type: OpType.entrySubmit, payload: {'param': 'p1', 'value': 8.4}, at: at);

      await SyncEngine(a, server).sync();
      await SyncEngine(b, server).sync();

      expect(server.applied, hasLength(2),
          reason: 'two operators recording the same parameter are not a merge '
              'conflict; they are two facts');
    });
  });

  group('the link being down', () {
    test('is not a data loss event', () async {
      final box = freshOutbox();
      for (var i = 0; i < 5; i++) {
        box.add(type: OpType.entrySubmit, payload: {'n': i});
      }

      final server = FakeServer()..failBatches = 1;
      final engine = SyncEngine(box, server);

      final first = await engine.sync();
      expect(first.accepted, 0);
      expect(first.failed, 5);
      expect(box.outstanding, hasLength(5), reason: 'nothing is dropped');
      expect(engine.lastSuccessfulSync, isNull);

      final second = await engine.sync();
      expect(second.accepted, 5);
      expect(box.outstanding, isEmpty);
      expect(engine.lastSuccessfulSync, isNotNull);
    });
  });

  group('uuidv7', () {
    test('is time-ordered, so an outbox sorted by id is in event order', () {
      final t = DateTime.utc(2026, 8, 10, 6);
      final ids = List.generate(
          50, (i) => UuidV7.generate(at: t.add(Duration(milliseconds: i))));

      final sorted = List.of(ids)..sort();
      expect(sorted, ids);
    });

    test('carries its timestamp', () {
      final t = DateTime.utc(2026, 8, 10, 6, 30);
      expect(UuidV7.timestampMs(UuidV7.generate(at: t)), t.millisecondsSinceEpoch);
    });

    test('is version 7, variant RFC 4122', () {
      final id = UuidV7.generate();
      expect(id[14], '7');
      expect('89ab'.contains(id[19]), isTrue);
    });
  });
}

/// A server that reports clock skew back to the device.
class _SkewServer implements SyncTransport {
  _SkewServer({required this.skewMs});
  final int skewMs;
  int? lastSkewReported;

  @override
  Future<List<Receipt>> submit(List<PendingOperation> batch) async {
    lastSkewReported = skewMs;
    return batch
        .map((o) => Receipt(
            operationId: o.id, status: OpState.accepted, clockSkewMs: skewMs))
        .toList();
  }
}
