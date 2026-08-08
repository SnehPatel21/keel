/// Exact base-10 arithmetic for KeelExpr.
///
/// `0.1 + 0.2` must be `0.3`. Process values originate in PostgreSQL `numeric`
/// columns, and a totaliser reading can exceed a double's 15-17 significant
/// digits, so binary floating point is unusable here - see
/// `spec/keel-expr.md`.
///
/// Implemented on Dart's built-in `BigInt` rather than taking a dependency:
/// this package is compiled into a mobile app that must ship into air-gapped
/// plants, and every dependency is an SBOM entry someone has to justify.
/// Because it is hand-rolled it carries its own dedicated test suite.
library;

/// A value equal to [unscaled] / 10^[scale].
final class Dec implements Comparable<Dec> {
  final BigInt unscaled;
  final int scale;

  const Dec._(this.unscaled, this.scale);

  static final Dec zero = Dec._(BigInt.zero, 0);
  static final Dec one = Dec._(BigInt.one, 0);

  static Dec fromInt(int v) => Dec._(BigInt.from(v), 0);

  /// Parses plain or exponent decimal notation. Never touches `double`.
  factory Dec.parse(String raw) {
    final s = raw.trim();
    if (s.isEmpty) throw FormatException('empty number', raw);

    var i = 0;
    var negative = false;
    if (i < s.length && (s[i] == '+' || s[i] == '-')) {
      negative = s[i] == '-';
      i++;
    }

    final digits = StringBuffer();
    var fracDigits = 0;
    var sawDigit = false;

    while (i < s.length && _isDigit(s.codeUnitAt(i))) {
      digits.writeCharCode(s.codeUnitAt(i));
      sawDigit = true;
      i++;
    }
    if (i < s.length && s[i] == '.') {
      i++;
      while (i < s.length && _isDigit(s.codeUnitAt(i))) {
        digits.writeCharCode(s.codeUnitAt(i));
        fracDigits++;
        sawDigit = true;
        i++;
      }
    }
    if (!sawDigit) throw FormatException('no digits', raw);

    var exponent = 0;
    if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
      i++;
      var expNeg = false;
      if (i < s.length && (s[i] == '+' || s[i] == '-')) {
        expNeg = s[i] == '-';
        i++;
      }
      final e = StringBuffer();
      while (i < s.length && _isDigit(s.codeUnitAt(i))) {
        e.writeCharCode(s.codeUnitAt(i));
        i++;
      }
      if (e.isEmpty) throw FormatException('malformed exponent', raw);
      if (e.length > 6) throw FormatException('exponent out of range', raw);
      exponent = int.parse(e.toString());
      if (expNeg) exponent = -exponent;
    }
    if (i != s.length) throw FormatException('malformed number', raw);

    var value = BigInt.parse(digits.toString());
    if (negative) value = -value;

    var sc = fracDigits - exponent;
    if (sc < 0) {
      value *= _pow10(-sc);
      sc = 0;
    }
    return Dec._(value, sc);
  }

  bool get isZero => unscaled == BigInt.zero;
  bool get isNegative => unscaled.isNegative;

  Dec operator -() => Dec._(-unscaled, scale);
  Dec get abs => isNegative ? -this : this;

  Dec operator +(Dec other) {
    final s = scale > other.scale ? scale : other.scale;
    return Dec._(_rescale(this, s) + _rescale(other, s), s);
  }

  Dec operator -(Dec other) => this + (-other);

  Dec operator *(Dec other) =>
      Dec._(unscaled * other.unscaled, scale + other.scale);

  /// Division to a fixed scale, rounded half away from zero.
  ///
  /// The scale is specified rather than inherited from the platform because
  /// .NET `decimal` and this implementation would otherwise disagree at their
  /// respective precision limits, and "whatever the runtime does" is not a
  /// specification.
  Dec divide(Dec other, int resultScale) {
    // ArgumentError, not an Exception: at this level a zero divisor is a
    // caller bug. KeelExpr checks for it first and raises a proper
    // ExprEvaluationException, so reaching here means a caller skipped that.
    if (other.isZero) throw ArgumentError.value(other, 'other', 'division by zero');
    // this/other * 10^resultScale
    //   = (ua * 10^(sb + resultScale)) / (ub * 10^sa)
    final num = unscaled * _pow10(other.scale + resultScale);
    final den = other.unscaled * _pow10(scale);
    return Dec._(_divRoundHalfAwayFromZero(num, den), resultScale);
  }

  /// Remainder with the sign of the dividend, as the spec requires.
  Dec remainder(Dec other) {
    // ArgumentError, not an Exception: at this level a zero divisor is a
    // caller bug. KeelExpr checks for it first and raises a proper
    // ExprEvaluationException, so reaching here means a caller skipped that.
    if (other.isZero) throw ArgumentError.value(other, 'other', 'division by zero');
    final s = scale > other.scale ? scale : other.scale;
    // BigInt.remainder truncates toward zero, which is what keeps the sign of
    // the dividend. BigInt.% would return a non-negative result instead.
    return Dec._(_rescale(this, s).remainder(_rescale(other, s)), s);
  }

  /// Rounds to [places] decimals, half away from zero.
  Dec round([int places = 0]) {
    if (places >= scale) return this;
    final drop = scale - places;
    return Dec._(
        _divRoundHalfAwayFromZero(unscaled, _pow10(drop)), places);
  }

  Dec floor() {
    if (scale <= 0) return this;
    final p = _pow10(scale);
    var q = unscaled ~/ p;
    if (unscaled.isNegative && q * p != unscaled) q -= BigInt.one;
    return Dec._(q, 0);
  }

  Dec ceil() {
    if (scale <= 0) return this;
    final p = _pow10(scale);
    var q = unscaled ~/ p;
    if (!unscaled.isNegative && q * p != unscaled) q += BigInt.one;
    return Dec._(q, 0);
  }

  @override
  int compareTo(Dec other) {
    final s = scale > other.scale ? scale : other.scale;
    return _rescale(this, s).compareTo(_rescale(other, s));
  }

  bool operator <(Dec o) => compareTo(o) < 0;
  bool operator <=(Dec o) => compareTo(o) <= 0;
  bool operator >(Dec o) => compareTo(o) > 0;
  bool operator >=(Dec o) => compareTo(o) >= 0;

  @override
  bool operator ==(Object other) => other is Dec && compareTo(other) == 0;

  @override
  int get hashCode => _canonical().hashCode;

  /// Canonical text: plain decimal, no exponent, no trailing fraction zeros,
  /// one representation of zero. Matches the KCF number rules so a computed
  /// value renders identically wherever it is produced.
  @override
  String toString() => _canonical();

  String _canonical() {
    if (isZero) return '0';

    final negative = unscaled.isNegative;
    var digits = unscaled.abs().toString();

    String out;
    if (scale <= 0) {
      out = digits + '0' * -scale;
    } else {
      if (digits.length <= scale) {
        digits = '0' * (scale - digits.length + 1) + digits;
      }
      final cut = digits.length - scale;
      out = '${digits.substring(0, cut)}.${digits.substring(cut)}';
      out = out.replaceFirst(RegExp(r'0+$'), '');
      if (out.endsWith('.')) out = out.substring(0, out.length - 1);
    }

    return negative ? '-$out' : out;
  }

  // ------------------------------------------------------------- internals

  static BigInt _rescale(Dec d, int target) =>
      target == d.scale ? d.unscaled : d.unscaled * _pow10(target - d.scale);

  /// Truncating division, then round away from zero when the remainder is at
  /// least half the divisor. Half-away-from-zero, not banker's rounding: the
  /// spec fixes it so every implementation agrees.
  static BigInt _divRoundHalfAwayFromZero(BigInt num, BigInt den) {
    if (den.isNegative) {
      num = -num;
      den = -den;
    }
    final q = num ~/ den;
    final r = num.remainder(den);
    if (r == BigInt.zero) return q;
    final twice = (r.isNegative ? -r : r) * BigInt.two;
    if (twice >= den) {
      return num.isNegative ? q - BigInt.one : q + BigInt.one;
    }
    return q;
  }

  static final Map<int, BigInt> _pow10Cache = {};

  static BigInt _pow10(int n) {
    if (n < 0) throw ArgumentError('negative power of ten: $n');
    return _pow10Cache.putIfAbsent(n, () => BigInt.from(10).pow(n));
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
}
