import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:keel_core/keel_core.dart';
import 'package:test/test.dart';

/// Runs `spec/canon-conformance.json` — the same fixture executed by the
/// PostgreSQL suite (`db/tests/0004`) and the .NET suite. Three independent
/// implementations agreeing on the same bytes is the only thing that makes the
/// offline verifier's claim meaningful.
void main() {
  final repoRoot = _findRepoRoot();
  final fixtureFile =
      File('${repoRoot.path}/spec/canon-conformance.json');
  final fixture =
      jsonDecode(fixtureFile.readAsStringSync()) as Map<String, dynamic>;
  final cases = (fixture['cases'] as List).cast<Map<String, dynamic>>();

  // The fixture's `input` must be re-read with the precision-preserving
  // reader, not the decoded map: jsonDecode has already turned its numbers
  // into doubles by this point.
  final rawCaseInputs = _extractRawInputs(fixtureFile.readAsStringSync());

  test('fixture is not trivial', () {
    expect(cases.length, greaterThanOrEqualTo(40));
    expect(fixture['kcfVersion'], KeelCanonical.version);
    expect(rawCaseInputs.length, cases.length,
        reason: 'every case must have a raw input extracted');
  });

  for (var i = 0; i < cases.length; i++) {
    final c = cases[i];
    final name = c['name'] as String;
    final expected = c['expected'] as String;
    final expectedSha = c['expected_sha256'] as String;

    test('$name — canonical string', () {
      final actual = KeelCanonical.serializeSource(rawCaseInputs[i]);
      expect(actual, expected);
    });

    test('$name — sha256', () {
      final bytes =
          KeelCanonical.serializeToUtf8(JsonReader.parse(rawCaseInputs[i]));
      expect(sha256.convert(bytes).toString(), expectedSha);
    });
  }

  group('specification properties', () {
    test('duplicate keys are rejected, not silently resolved', () {
      expect(
        () => KeelCanonical.serializeSource('{"a":1,"a":2}'),
        throwsA(isA<KeelCanonicalException>()),
      );
    });

    test('numbers never round-trip through binary floating point', () {
      const precise = '0.1000000000000000055511151231257827';
      expect(KeelCanonical.normalizeNumber(precise), precise);

      // 60 significant digits, far beyond a double's 15–17.
      const big =
          '123456789012345678901234567890.123456789012345678901234567891';
      expect(KeelCanonical.normalizeNumber(big), big);
    });

    test('key order is by UTF-8 bytes, not UTF-16 code units', () {
      // U+FF3A (UTF-8 EF BC BA) vs U+1F600 (UTF-8 F0 9F 98 80).
      // By UTF-8 bytes EF < F0, so the fullwidth Z sorts first. By UTF-16 the
      // astral character begins with surrogate D83D, which is LESS than FF3A —
      // the opposite order. This is where KCF departs from RFC 8785.
      const json = '{"\u{1F600}":1,"Ｚ":2}';
      expect(KeelCanonical.serializeSource(json),
          '{"Ｚ":2,"\u{1F600}":1}');
    });

    test('lone surrogates are rejected rather than replaced', () {
      final lone = String.fromCharCodes([0x22, 0xd800, 0x22]);
      expect(
        () => KeelCanonical.serializeToUtf8(JsonString(
            String.fromCharCode(0xd800))),
        throwsA(isA<KeelCanonicalException>()),
      );
      expect(lone.length, 3); // guard against the literal being mangled
    });

    test('negative zero has exactly one representation', () {
      expect(KeelCanonical.normalizeNumber('-0'), '0');
      expect(KeelCanonical.normalizeNumber('-0.000'), '0');
      expect(KeelCanonical.normalizeNumber('0e100'), '0');
    });
  });
}

Directory _findRepoRoot() {
  var dir = Directory.current;
  while (true) {
    if (File('${dir.path}/spec/canon-conformance.json').existsSync()) return dir;
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError(
          'Could not locate spec/canon-conformance.json from ${Directory.current.path}');
    }
    dir = parent;
  }
}

/// Pulls each case's `input` out of the fixture as literal source text.
///
/// Necessary because the fixture is itself JSON: decoding it normally would
/// convert the very numbers under test into doubles before the canonicaliser
/// ever sees them.
List<String> _extractRawInputs(String source) {
  final root = JsonReader.parse(source) as JsonObject;
  final cases = root.members.firstWhere((m) => m.key == 'cases').value as JsonArray;
  return cases.items.map((c) {
    final obj = c as JsonObject;
    final input = obj.members.firstWhere((m) => m.key == 'input').value;
    return _reemit(input);
  }).toList();
}

/// Re-emits a parsed value as JSON source, keeping number literals verbatim.
String _reemit(JsonValue v) {
  switch (v) {
    case JsonNull():
      return 'null';
    case JsonBool(:final value):
      return value ? 'true' : 'false';
    case JsonNumber(:final raw):
      return raw;
    case JsonString(:final value):
      return jsonEncode(value);
    case JsonArray(:final items):
      return '[${items.map(_reemit).join(',')}]';
    case JsonObject(:final members):
      return '{${members.map((m) => '${jsonEncode(m.key)}:${_reemit(m.value)}').join(',')}}';
  }
}
