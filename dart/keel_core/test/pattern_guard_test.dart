import 'package:keel_core/keel_core.dart';
import 'package:keel_core/src/pattern_guard.dart';
import 'package:test/test.dart';

/// Mirrors the .NET PatternGuard table exactly. Both implementations must
/// accept and reject the same patterns, or `matches()` means different things
/// on a phone and on the server - which is the failure this whole conformance
/// discipline exists to prevent.
void main() {
  group('safe patterns are accepted', () {
    for (final p in [
      'BLR-[0-9]+',
      'abc|def',
      '(ab)+',
      '(abc)+|(def)+',
      r'BLR-\d+',
      'colou?r',
      '[^0-9]*',
      r'^a.*z$',
    ]) {
      test(p, () => PatternGuard.validate(p));
    }
  });

  group('unsafe or unsupported patterns are rejected', () {
    for (final p in [
      '(a+)+', // nested quantifier
      '(a|aa)+', // quantified alternation
      '(a*)*',
      'a**', // stacked quantifier
      'a{2,3}', // counted repetition
      '(?=a)a', // lookahead
      '(?:a)', // non-capturing group
      '(a', // unterminated group
      '[a', // unterminated class
      '[]', // empty class
      '+a', // nothing to repeat
      r'\p{L}', // unicode property
      'a)', // unmatched close
    ]) {
      test(p, () {
        expect(() => PatternGuard.validate(p),
            throwsA(isA<ExprCompileException>()));
      });
    }
  });

  test('rejection happens at COMPILE time, not evaluation', () {
    // The point of the restriction: an unsafe pattern can never reach a
    // device, so an operator can never be stalled mid-round by one.
    expect(
      () => KeelExpression.compile("matches('aaaaaaaaaaaaaaaaa!', '(a+)+b')"),
      throwsA(predicate((e) =>
          e is ExprCompileException && e.message.contains('quantifier'))),
    );
  });

  test('an over-long pattern is rejected', () {
    expect(() => PatternGuard.validate('a' * 513),
        throwsA(isA<ExprCompileException>()));
  });
}
