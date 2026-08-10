import 'outbox.dart';

/// One named obligation an [OutboxStore] implementation must meet.
class StoreContractCase {
  const StoreContractCase(this.name, this.run);
  final String name;
  final void Function(OutboxStore Function() open) run;
}

class StoreContractViolation implements Exception {
  StoreContractViolation(this.message);
  final String message;
  @override
  String toString() => 'outbox store contract: $message';
}

void _require(bool condition, String message) {
  if (!condition) throw StoreContractViolation(message);
}

/// The behaviour every outbox store must have, as executable obligations.
///
/// This lives in `lib/`, not `test/`, on purpose. The store that will
/// actually ship is SQLCipher on a rugged Android device, and it cannot be
/// written in this repository or tested on this machine. What CAN be done is
/// to write down exactly what it has to do, in code, so that the day it is
/// written it is either provably correct or provably not.
///
/// It is also dependency free — no `package:test` — so an implementation
/// living in any package can run it.
///
/// [open] must return a store over the SAME underlying storage each time it
/// is called. Calling it again models the app being killed and relaunched,
/// which is the only way to test the property that matters most: that
/// nothing captured in the field is lost when the process dies.
List<StoreContractCase> outboxStoreContract() => [
      StoreContractCase('an empty store loads empty', (open) {
        final s = open();
        _require(s.load().isEmpty, 'a fresh store returned operations');
        _require(s.readCounter() == 0, 'a fresh store had a non-zero counter');
      }),

      StoreContractCase('appended operations survive a reopen', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        for (var i = 0; i < 25; i++) {
          box.add(type: OpType.entrySubmit, payload: {'n': i});
        }

        // The app is killed. Nothing is flushed, nothing is tidied up.
        final reopened = Outbox(open(), deviceId: 'contract');
        _require(reopened.all.length == 25,
            'expected 25 operations after reopen, found ${reopened.all.length}');
        _require(reopened.outstanding.length == 25,
            'operations came back settled when they were never sent');
      }),

      StoreContractCase('operations reload in monotonic order', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        for (var i = 0; i < 30; i++) {
          box.add(type: OpType.entrySubmit, payload: {'n': i});
        }

        final reloaded = Outbox(open(), deviceId: 'contract').all;
        for (var i = 1; i < reloaded.length; i++) {
          _require(reloaded[i].monotonicSeq > reloaded[i - 1].monotonicSeq,
              'operations reloaded out of order at index $i');
        }
      }),

      StoreContractCase('a state change survives a reopen', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        final op = box.add(type: OpType.entrySubmit, payload: {'n': 1});

        op.state = OpState.rejected;
        op.rejectCode = 'DEVICE_UNKNOWN';
        op.rejectMessage = 'This device is not registered.';
        box.record(op);

        final reopened = Outbox(open(), deviceId: 'contract');
        final back = reopened.all.single;
        _require(back.state == OpState.rejected,
            'a refusal did not survive a reopen (state ${back.state})');
        _require(back.rejectCode == 'DEVICE_UNKNOWN',
            'the reject code was lost');
        _require(back.rejectMessage != null,
            'the reject message was lost, so the operator is told nothing');
      }),

      StoreContractCase('an accepted operation does not come back outstanding',
          (open) {
        final box = Outbox(open(), deviceId: 'contract');
        final a = box.add(type: OpType.entrySubmit, payload: {'n': 1});
        final b = box.add(type: OpType.entrySubmit, payload: {'n': 2});

        a.state = OpState.accepted;
        box.record(a);

        final reopened = Outbox(open(), deviceId: 'contract');
        _require(reopened.outstanding.length == 1,
            'expected 1 outstanding after one was accepted, '
            'found ${reopened.outstanding.length}');
        _require(reopened.outstanding.single.id == b.id,
            'the wrong operation came back outstanding');
      }),

      StoreContractCase('the payload round-trips exactly', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        final payload = <String, Object?>{
          'entry': {
            'id': '019fe800-0000-7000-8000-000000000001',
            'observedAtUtc': '2026-08-10T06:00:00.000Z',
            'observedOffsetMin': 330,
          },
          'values': [
            {'numValue': 9.8, 'note': 'unicode: Renée — स्नेह'},
            {'numValue': null, 'notRecordedReasonCode': 'INSTRUMENT_FAULT'},
          ],
          'flag': true,
        };
        box.add(type: OpType.entrySubmit, payload: payload);

        final back = Outbox(open(), deviceId: 'contract').all.single.payload;
        final entry = back['entry']! as Map;
        final values = back['values']! as List;

        _require(entry['observedOffsetMin'] == 330,
            'an integer changed type or value through storage');
        _require((values[0] as Map)['numValue'] == 9.8,
            'a decimal did not survive storage');
        _require((values[0] as Map)['note'].toString().contains('Renée'),
            'non-ASCII text did not survive storage');
        _require((values[1] as Map)['numValue'] == null,
            'a null became something else');
        _require(back['flag'] == true, 'a boolean did not survive storage');
      }),

      StoreContractCase('dependencies round-trip', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        final first = box.add(type: OpType.roundStart, payload: {'r': 1});
        box.add(
            type: OpType.entrySubmit,
            payload: {'n': 1},
            dependsOn: [first.id]);

        final reopened = Outbox(open(), deviceId: 'contract');
        final dependent =
            reopened.all.firstWhere((o) => o.type == OpType.entrySubmit);
        _require(dependent.dependsOn.length == 1 &&
                dependent.dependsOn.single == first.id,
            'a dependency was lost, so the server would park the operation '
            'as WAITING for something the device no longer knows about');
      }),

      StoreContractCase('the counter never goes backwards across a reopen',
          (open) {
        final box = Outbox(open(), deviceId: 'contract');
        for (var i = 0; i < 10; i++) {
          box.add(type: OpType.entrySubmit, payload: {'n': i});
        }
        final highWater = box.monotonicSeq;

        final reopened = Outbox(open(), deviceId: 'contract');
        _require(reopened.monotonicSeq >= highWater,
            'the counter went backwards on reopen ($highWater -> '
            '${reopened.monotonicSeq}). The server treats a regression as '
            'tamper and quarantines the device.');
        _require(reopened.nextSeq() > highWater,
            'the next sequence number reused one already issued');
      }),

      StoreContractCase('a lost counter is recovered from the operations',
          (open) {
        // Models a restore from backup where the counter did not come with
        // the data. Reusing sequence numbers would get the device
        // quarantined, so the operations -- which ARE durable -- are the
        // authority.
        final store = open();
        final box = Outbox(store, deviceId: 'contract');
        for (var i = 0; i < 7; i++) {
          box.add(type: OpType.entrySubmit, payload: {'n': i});
        }

        store.writeCounter(0);
        final recovered = Outbox(open(), deviceId: 'contract');
        _require(recovered.monotonicSeq == 7,
            'the counter was not recovered from the operations '
            '(got ${recovered.monotonicSeq}, expected 7)');
      }),

      StoreContractCase('timestamps survive as UTC instants', (open) {
        final at = DateTime.utc(2026, 8, 10, 6, 30, 15, 250);
        final box = Outbox(open(), deviceId: 'contract');
        box.add(type: OpType.entrySubmit, payload: {'n': 1}, at: at);

        final back = Outbox(open(), deviceId: 'contract').all.single;
        _require(back.createdAtDevice.toUtc() == at,
            'the device timestamp changed through storage '
            '(${back.createdAtDevice.toUtc()} vs $at). The server records the '
            'clock skew between this and its own time; a storage layer that '
            'shifts it invents skew that never happened.');
      }),

      StoreContractCase('a large outbox reloads intact', (open) {
        final box = Outbox(open(), deviceId: 'contract');
        for (var i = 0; i < 2000; i++) {
          box.add(type: OpType.entrySubmit, payload: {'n': i});
        }

        final reopened = Outbox(open(), deviceId: 'contract');
        _require(reopened.all.length == 2000,
            'a 30-day backlog did not reload intact '
            '(${reopened.all.length} of 2000)');
        _require(reopened.all.last.payload['n'] == 1999,
            'the tail of a large outbox was lost or reordered');
      }),
    ];
