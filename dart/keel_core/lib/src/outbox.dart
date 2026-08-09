import 'dart:convert';
import 'dart:io';

import 'uuid_v7.dart';

/// What has happened to an operation, from the device's point of view.
///
/// REJECTED is terminal and VISIBLE. It is never silently dropped -- silent
/// drop is precisely the failure behind the "the work being done by users
/// doesn't save" complaints that dog every incumbent in this category.
enum OpState { pending, inFlight, accepted, duplicate, waiting, rejected }

/// Operation types the protocol carries.
enum OpType {
  entryDraftSave,
  entrySubmit,
  entryCorrect,
  signatureApply,
  attachmentRef,
  handoverItemAck,
  roundStart,
  roundAbandon,
}

class PendingOperation {
  PendingOperation({
    required this.id,
    required this.type,
    required this.payload,
    required this.monotonicSeq,
    required this.createdAtDevice,
    this.dependsOn = const [],
    this.state = OpState.pending,
    this.attemptCount = 0,
    this.rejectCode,
    this.rejectMessage,
    this.waitingOn = const [],
  });

  final String id;
  final OpType type;
  final Map<String, Object?> payload;
  final List<String> dependsOn;

  /// Device ordering. NOT the wall clock -- see [Outbox.nextSeq].
  final int monotonicSeq;

  /// Kept as metadata. The server's receipt time is authoritative; an
  /// auditor will ask which is which, so both are retained.
  final DateTime createdAtDevice;

  OpState state;
  int attemptCount;
  String? rejectCode;
  String? rejectMessage;
  List<String> waitingOn;

  bool get isSettled =>
      state == OpState.accepted ||
      state == OpState.duplicate ||
      state == OpState.rejected;

  Map<String, Object?> toJson() => {
        'id': id,
        'type': type.name,
        'payload': payload,
        'dependsOn': dependsOn,
        'monotonicSeq': monotonicSeq,
        'createdAtDevice': createdAtDevice.toUtc().toIso8601String(),
        'state': state.name,
        'attemptCount': attemptCount,
        if (rejectCode != null) 'rejectCode': rejectCode,
        if (rejectMessage != null) 'rejectMessage': rejectMessage,
        if (waitingOn.isNotEmpty) 'waitingOn': waitingOn,
      };

  static PendingOperation fromJson(Map<String, Object?> j) => PendingOperation(
        id: j['id']! as String,
        type: OpType.values.firstWhere((t) => t.name == j['type']),
        payload: Map<String, Object?>.from(j['payload']! as Map),
        dependsOn: (j['dependsOn'] as List?)?.cast<String>() ?? const [],
        monotonicSeq: j['monotonicSeq']! as int,
        createdAtDevice: DateTime.parse(j['createdAtDevice']! as String),
        state: OpState.values.firstWhere((s) => s.name == j['state']),
        attemptCount: j['attemptCount']! as int,
        rejectCode: j['rejectCode'] as String?,
        rejectMessage: j['rejectMessage'] as String?,
        waitingOn: (j['waitingOn'] as List?)?.cast<String>() ?? const [],
      );
}

/// Where the outbox lives between launches.
abstract class OutboxStore {
  List<PendingOperation> load();
  void append(PendingOperation op);
  void update(PendingOperation op);

  /// The monotonic counter, persisted separately so it survives a crash
  /// between appending an operation and writing it.
  int readCounter();
  void writeCounter(int value);
}

class InMemoryOutboxStore implements OutboxStore {
  final List<PendingOperation> _ops = [];
  int _counter = 0;

  @override
  List<PendingOperation> load() => List.of(_ops);
  @override
  void append(PendingOperation op) => _ops.add(op);
  @override
  void update(PendingOperation op) {
    final i = _ops.indexWhere((o) => o.id == op.id);
    if (i >= 0) _ops[i] = op;
  }

  @override
  int readCounter() => _counter;
  @override
  void writeCounter(int value) => _counter = value;
}

/// Append-only JSON Lines on disk.
///
/// Append-only on purpose: a crash mid-write can lose the tail but cannot
/// corrupt what came before, and a truncated last line is discarded on load
/// rather than taking the file with it. On a real device this is SQLite
/// under SQLCipher; the shape is the same and the tests are the same.
class FileOutboxStore implements OutboxStore {
  FileOutboxStore(this.path) : _counterPath = '$path.seq';

  final String path;
  final String _counterPath;

  @override
  List<PendingOperation> load() {
    final f = File(path);
    if (!f.existsSync()) return [];

    // Later records for the same id supersede earlier ones, so the log can
    // be appended to rather than rewritten.
    final byId = <String, PendingOperation>{};
    for (final line in f.readAsLinesSync()) {
      if (line.trim().isEmpty) continue;
      try {
        final op = PendingOperation.fromJson(
            jsonDecode(line) as Map<String, Object?>);
        byId[op.id] = op;
      } on FormatException {
        // A half-written final line from a crash. Everything before it is
        // intact, which is the whole reason the file is append-only.
        continue;
      }
    }
    final ops = byId.values.toList()
      ..sort((a, b) => a.monotonicSeq.compareTo(b.monotonicSeq));
    return ops;
  }

  @override
  void append(PendingOperation op) => _write(op);
  @override
  void update(PendingOperation op) => _write(op);

  void _write(PendingOperation op) {
    File(path).writeAsStringSync('${jsonEncode(op.toJson())}\n',
        mode: FileMode.append, flush: true);
  }

  @override
  int readCounter() {
    final f = File(_counterPath);
    if (!f.existsSync()) return 0;
    return int.tryParse(f.readAsStringSync().trim()) ?? 0;
  }

  @override
  void writeCounter(int value) =>
      File(_counterPath).writeAsStringSync('$value', flush: true);
}

/// The device's append-only outbox.
///
/// Nothing here is ever mutated or deleted once submitted. A correction is a
/// new operation carrying `supersedesId`, which is what makes conflict
/// resolution mostly cease to exist: two operators recording the same
/// parameter are not a merge conflict, they are two facts.
class Outbox {
  Outbox(this.store, {required this.deviceId}) {
    _ops = store.load();
    _counter = store.readCounter();

    // A counter behind the operations it has already issued means the
    // counter write was lost in a crash. Recover from the operations, which
    // are the durable record.
    final highest = _ops.fold<int>(0, (m, o) => o.monotonicSeq > m ? o.monotonicSeq : m);
    if (highest > _counter) {
      _counter = highest;
      store.writeCounter(_counter);
    }
  }

  final OutboxStore store;
  final String deviceId;

  late List<PendingOperation> _ops;
  late int _counter;

  List<PendingOperation> get all => List.unmodifiable(_ops);
  int get monotonicSeq => _counter;

  /// A counter that survives reboot AND clock changes.
  ///
  /// Wall-clock time is not device ordering. A phone whose clock jumps back
  /// six hours -- an operator fixing a timezone, a tablet resyncing NTP after
  /// a week offline -- would otherwise emit operations that appear to precede
  /// ones already sent. The counter is persisted before the operation, so a
  /// crash can waste a number but can never reuse one.
  int nextSeq() {
    _counter += 1;
    store.writeCounter(_counter);
    return _counter;
  }

  PendingOperation add({
    required OpType type,
    required Map<String, Object?> payload,
    List<String> dependsOn = const [],
    DateTime? at,
  }) {
    final now = (at ?? DateTime.now()).toUtc();
    final op = PendingOperation(
      id: UuidV7.generate(at: now),
      type: type,
      payload: payload,
      dependsOn: dependsOn,
      monotonicSeq: nextSeq(),
      createdAtDevice: now,
    );
    _ops.add(op);
    store.append(op);
    return op;
  }

  void record(PendingOperation op) {
    final i = _ops.indexWhere((o) => o.id == op.id);
    if (i >= 0) _ops[i] = op;
    store.update(op);
  }

  /// Everything still owed to the server, oldest first.
  ///
  /// WAITING is included: its dependency may have arrived since. REJECTED is
  /// not -- it is terminal, and retrying it forever would bury the one thing
  /// the operator needs to see.
  List<PendingOperation> get outstanding => _ops
      .where((o) => o.state == OpState.pending ||
          o.state == OpState.inFlight ||
          o.state == OpState.waiting)
      .toList()
    ..sort((a, b) => a.monotonicSeq.compareTo(b.monotonicSeq));

  List<PendingOperation> get rejected =>
      _ops.where((o) => o.state == OpState.rejected).toList();
}
