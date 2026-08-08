import 'dart:convert';
import 'dart:io';

import 'package:keel_core/keel_core.dart';
import 'package:test/test.dart';

/// Runs `spec/expr-conformance.json` - the same fixture the .NET suite
/// executes. Until this passed, KeelExpr had one implementation and its
/// fixture was a regression suite rather than an agreement proof.
void main() {
  final root = _findRepoRoot();
  final fixture = jsonDecode(
          File('${root.path}/spec/expr-conformance.json').readAsStringSync())
      as Map<String, dynamic>;

  final cases = (fixture['cases'] as List).cast<Map<String, dynamic>>();
  final ctxJson = fixture['context'] as Map<String, dynamic>;
  final knownCodes = (ctxJson['p'] as Map<String, dynamic>).keys.toSet();
  ExprContext ctx() => _FixtureContext(ctxJson);

  test('fixture is not trivial', () {
    expect(cases.length, greaterThanOrEqualTo(70));
    expect(fixture['exprVersion'], KeelExpression.version);
  });

  for (final c in cases) {
    final name = c['name'] as String;
    final source = c['expr'] as String;

    if (c.containsKey('error')) {
      final phase = c['error'] as String;
      test('$name - $phase error', () {
        if (phase == 'compile') {
          expect(
            () => KeelExpression.compile(source, knownParameterCodes: knownCodes),
            throwsA(isA<ExprCompileException>()),
          );
        } else {
          final e =
              KeelExpression.compile(source, knownParameterCodes: knownCodes);
          expect(() => e.evaluate(ctx()), throwsA(isA<Exception>()));
        }
      });
      continue;
    }

    test(name, () {
      final e = KeelExpression.compile(source, knownParameterCodes: knownCodes);
      expect(e.evaluate(ctx()).render(), c['expect'] as String);
    });
  }

  group('specification properties', () {
    test('prior() marks the expression server-only', () {
      final e = KeelExpression.compile(
          'p.steam_pressure - prior(p.steam_pressure, 1)',
          knownParameterCodes: knownCodes);
      expect(e.requiresServer, isTrue);

      final plain = KeelExpression.compile('p.steam_pressure > 9',
          knownParameterCodes: knownCodes);
      expect(plain.requiresServer, isFalse);
    });

    test('a device must not silently skip a server-only rule', () {
      final e = KeelExpression.compile('prior(p.steam_pressure, 1) > 9',
          knownParameterCodes: knownCodes);
      expect(
        () => e.evaluate(ServerOnlyUnavailable(ctx())),
        throwsA(predicate((x) =>
            x is ExprEvaluationException &&
            x.message.contains('PENDING_SERVER_VALIDATION'))),
      );
    });

    test('null condition coerces to false rather than throwing', () {
      final e = KeelExpression.compile('p.remarks > 5',
          knownParameterCodes: knownCodes);
      expect(e.evaluate(ctx()).isNull, isTrue);
      expect(e.evaluateCondition(ctx()), isFalse);
    });

    test('unknown parameter codes are rejected at compile time', () {
      expect(
        () => KeelExpression.compile('p.typo_here > 1',
            knownParameterCodes: knownCodes),
        throwsA(isA<ExprCompileException>()),
      );
      // Without a known-code set the check is skipped, which is why template
      // validation must always pass one.
      KeelExpression.compile('p.typo_here > 1');
    });

    test('referenced parameters are reported', () {
      final e = KeelExpression.compile(
          'p.drum_level > 60 and p.steam_pressure < 10',
          knownParameterCodes: knownCodes);
      expect(e.referencedParameters.toList()..sort(),
          ['drum_level', 'steam_pressure']);
    });
  });
}

Directory _findRepoRoot() {
  var dir = Directory.current;
  while (true) {
    if (File('${dir.path}/spec/expr-conformance.json').existsSync()) return dir;
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('Could not locate spec/expr-conformance.json');
    }
    dir = parent;
  }
}

final class _FixtureContext implements ExprContext {
  final Map<String, dynamic> ctx;
  _FixtureContext(this.ctx);

  @override
  DateTime get now => DateTime.parse(ctx['now'] as String).toUtc();

  @override
  ExprValue parameter(String code, String member) {
    final p = (ctx['p'] as Map<String, dynamic>)[code];
    if (p == null) {
      throw ExprEvaluationException("No parameter '$code' in the fixture context.");
    }
    final m = p as Map<String, dynamic>;
    return switch (member) {
      'value' => _fromJson(m['value']),
      'breach_level' => ExprValue.string(m['breach_level'] as String),
      'isBlank' => ExprValue.boolean(_isBlank(m['value'])),
      _ => throw ExprEvaluationException("Unknown member '$member'."),
    };
  }

  @override
  ExprValue scalar(String root, String member) =>
      ExprValue.string((ctx[root] as Map<String, dynamic>)[member] as String);

  @override
  ExprValue prior(String code, int n) {
    final arr = (ctx['prior'] as Map<String, dynamic>)[code] as List?;
    if (arr == null || n < 1 || n > arr.length) return ExprValue.nul;
    return _fromJson(arr[n - 1]);
  }

  static bool _isBlank(Object? v) =>
      v == null || (v is String && v.isEmpty);

  /// Numbers are carried as JSON strings in the fixture so their exact decimal
  /// form survives the file; parsing them as JSON numbers would route them
  /// through a double.
  static ExprValue _fromJson(Object? v) {
    if (v == null) return ExprValue.nul;
    if (v is bool) return ExprValue.boolean(v);
    if (v is String) {
      if (v.isNotEmpty && RegExp(r'^-?[0-9.]').hasMatch(v)) {
        try {
          return ExprValue.number(Dec.parse(v));
        } on FormatException {
          return ExprValue.string(v);
        }
      }
      return ExprValue.string(v);
    }
    throw ExprEvaluationException('Unsupported fixture value: $v');
  }
}
