// Which outbox store this build gets.
//
// The web build has no filesystem and no dart:ffi, so it cannot even COMPILE
// against package:sqlite3 — the import has to be resolved away, not
// branched on at runtime. That is what a conditional export is for.
//
// The io implementation is the real one: SQLite, and on a device SQLCipher.
// The web one is in memory, because a browser tab is not a rugged device and
// pretending otherwise would be the wrong kind of convenient.
export 'platform_store_io.dart'
    if (dart.library.js_interop) 'platform_store_web.dart';
