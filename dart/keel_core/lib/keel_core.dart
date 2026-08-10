/// Keel core: the specifications that must agree across every implementation.
///
/// This package exists so a phone, a server and a standalone offline verifier
/// compute the same bytes from the same input. It is deliberately dependency
/// free apart from test-only packages.
library;

export 'src/canonical.dart';
export 'src/decimal.dart';
export 'src/expr.dart';
export 'src/json_value.dart';

// The offline half. Pure Dart with no Flutter and no database driver: the
// storage and the transport are both interfaces, so the behaviour that has to
// be right -- what the device does when the network misbehaves -- is testable
// without a device, a network or a broker.
export 'src/http_transport.dart';
export 'src/outbox.dart';

// The obligations any OutboxStore must meet, as executable cases. In lib/
// rather than test/ because the store that ships is SQLCipher on a rugged
// device, written elsewhere -- so what "behaves correctly" means is written
// down once and every implementation runs it.
export 'src/outbox_store_contract.dart';
export 'src/sync_engine.dart';
export 'src/sync_ledger.dart';
export 'src/uuid_v7.dart';
