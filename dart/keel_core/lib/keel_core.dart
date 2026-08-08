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
