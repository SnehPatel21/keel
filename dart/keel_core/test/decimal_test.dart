import 'package:keel_core/src/decimal.dart';
import 'package:test/test.dart';

/// Dedicated tests for the hand-rolled decimal.
///
/// KeelExpr's conformance fixture exercises this indirectly, but a fault in
/// arithmetic is exactly the kind of thing that hides behind a passing
/// higher-level suite, so it is pinned directly here as well.
void main() {
  Dec d(String s) => Dec.parse(s);

  group('parsing and rendering', () {
    test('round-trips plain decimals', () {
      for (final s in ['0', '1', '-1', '9.6', '-42.5', '0.001', '1000']) {
        expect(d(s).toString(), s);
      }
    });

    test('normalises trailing zeros and negative zero', () {
      expect(d('1.2300').toString(), '1.23');
      expect(d('1.000').toString(), '1');
      expect(d('-0').toString(), '0');
      expect(d('-0.000').toString(), '0');
      expect(d('0e100').toString(), '0');
    });

    test('expands exponent notation', () {
      expect(d('1e3').toString(), '1000');
      expect(d('1.5E-2').toString(), '0.015');
      expect(d('1e-20').toString(), '0.00000000000000000001');
    });

    test('keeps precision far beyond a double', () {
      const p = '0.1000000000000000055511151231257827';
      expect(d(p).toString(), p);
      const big = '123456789012345678901234567890.123456789012345678901234567891';
      expect(d(big).toString(), big);
    });

    test('rejects malformed input', () {
      for (final s in ['', 'abc', '1.2.3', '1e', '--1', '1e9999999']) {
        expect(() => d(s), throwsFormatException, reason: s);
      }
    });
  });

  group('arithmetic is exact', () {
    test('the canonical floating point failure does not occur', () {
      expect((d('0.1') + d('0.2')).toString(), '0.3');
      expect((d('9.6') - d('9.4')).toString(), '0.2');
      expect((d('1.1') * d('3')).toString(), '3.3');
    });

    test('addition and subtraction align scales', () {
      expect((d('1') + d('0.001')).toString(), '1.001');
      expect((d('1.5') - d('2')).toString(), '-0.5');
      expect((d('-1.5') + d('1.5')).toString(), '0');
    });

    test('multiplication accumulates scale without loss', () {
      expect((d('0.001') * d('0.001')).toString(), '0.000001');
      expect((d('-2.5') * d('4')).toString(), '-10');
    });
  });

  group('division rounds half away from zero at the specified scale', () {
    test('terminating quotients are exact', () {
      expect(d('10').divide(d('4'), 15).toString(), '2.5');
      expect(d('1').divide(d('8'), 15).toString(), '0.125');
    });

    test('repeating quotients round at 15 decimals', () {
      expect(d('1').divide(d('3'), 15).toString(), '0.333333333333333');
      // 2/3 = 0.666... -> the 16th digit is 6, so the 15th rounds up.
      expect(d('2').divide(d('3'), 15).toString(), '0.666666666666667');
    });

    test('rounds away from zero, not to even, and symmetrically', () {
      expect(d('1').divide(d('2'), 0).toString(), '1'); // 0.5  -> 1
      expect(d('3').divide(d('2'), 0).toString(), '2'); // 1.5  -> 2 (not 2 by chance: banker's would also give 2)
      expect(d('5').divide(d('2'), 0).toString(), '3'); // 2.5  -> 3, banker's would give 2
      expect(d('-5').divide(d('2'), 0).toString(), '-3'); // -2.5 -> -3
    });

    test('negative divisors keep the sign correct', () {
      expect(d('10').divide(d('-4'), 15).toString(), '-2.5');
      expect(d('-10').divide(d('-4'), 15).toString(), '2.5');
    });

    test('division by zero is a caller bug, not a value-domain exception', () {
      // Dart separates Error (programming fault) from Exception (expected
      // condition). KeelExpr checks for a zero divisor first and raises
      // ExprEvaluationException; reaching Dec with one means a caller skipped
      // that check, which is a bug.
      expect(() => d('1').divide(d('0'), 15), throwsArgumentError);
      expect(() => d('1').remainder(d('0')), throwsArgumentError);
    });
  });

  group('remainder takes the sign of the dividend', () {
    test('matches the specification', () {
      expect(d('10').remainder(d('3')).toString(), '1');
      expect(d('-7').remainder(d('3')).toString(), '-1');
      expect(d('7').remainder(d('-3')).toString(), '1');
      expect(d('7.5').remainder(d('2')).toString(), '1.5');
    });
  });

  group('rounding, floor and ceiling', () {
    test('round is half away from zero', () {
      expect(d('2.5').round().toString(), '3');
      expect(d('-2.5').round().toString(), '-3');
      expect(d('3.14159').round(2).toString(), '3.14');
      expect(d('3.145').round(2).toString(), '3.15');
      expect(d('-3.145').round(2).toString(), '-3.15');
    });

    test('floor and ceil go toward negative and positive infinity', () {
      expect(d('1.5').floor().toString(), '1');
      expect(d('-1.5').floor().toString(), '-2');
      expect(d('1.5').ceil().toString(), '2');
      expect(d('-1.5').ceil().toString(), '-1');
      expect(d('-1').floor().toString(), '-1');
      expect(d('2').ceil().toString(), '2');
    });
  });

  group('comparison ignores scale', () {
    test('equal values with different scales compare equal', () {
      expect(d('1.50') == d('1.5'), isTrue);
      expect(d('1.50').compareTo(d('1.5')), 0);
      expect(d('0') == d('-0'), isTrue);
    });

    test('ordering is numeric, not lexical', () {
      expect(d('9') < d('10'), isTrue);
      expect(d('-10') < d('-9'), isTrue);
      expect(d('0.1') > d('0.09'), isTrue);
    });
  });
}
