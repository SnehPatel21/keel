// Which HTTP transport this build gets.
//
// The io implementation uses dart:io's HttpClient, which keeps keel_core
// dependency free -- this package compiles into an app that ships into
// air-gapped plants, and every package is an SBOM entry somebody has to
// justify. dart:io does not exist on the web, and the alternative was either
// a dependency here or a SECOND transport implementation that could drift
// from the one scripts/api-e2e.ps1 actually proves.
//
// So the web build compiles and runs -- capture, the outbox, the ledger, all
// of it -- and syncing says plainly that it needs the desktop or device
// build. A demo that quietly used different code from the product would be
// demonstrating the wrong thing.
export 'http_transport_io.dart'
    if (dart.library.js_interop) 'http_transport_web.dart';
