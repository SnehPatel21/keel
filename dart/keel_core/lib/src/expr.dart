/// KeelExpr v1 — Dart implementation.
///
/// Normative spec: `spec/keel-expr.md`.
/// Conformance fixture: `spec/expr-conformance.json`, shared with the .NET
/// implementation.
///
/// Runs on the device so a form behaves correctly with no network. The server
/// runs the same rules independently, because 21 CFR 11.10(f) means a check
/// enforced only on the client is not a check.
library;

import 'decimal.dart';
import 'pattern_guard.dart';

/// Fixed by the spec rather than inherited from the platform, so .NET and
/// Dart cannot disagree at their respective precision limits.
const int kDivisionScale = 15;

enum ExprKind { nul, number, string, boolean }

class ExprCompileException implements Exception {
  final String message;
  ExprCompileException(this.message);
  @override
  String toString() => 'ExprCompileException: $message';
}

class ExprEvaluationException implements Exception {
  final String message;
  ExprEvaluationException(this.message);
  @override
  String toString() => 'ExprEvaluationException: $message';
}

final class ExprValue {
  final ExprKind kind;
  final Dec? _num;
  final String? _str;
  final bool? _bool;

  const ExprValue._(this.kind, this._num, this._str, this._bool);

  static const ExprValue nul = ExprValue._(ExprKind.nul, null, null, null);
  static ExprValue number(Dec d) => ExprValue._(ExprKind.number, d, null, null);
  static ExprValue string(String s) => ExprValue._(ExprKind.string, null, s, null);
  static ExprValue boolean(bool b) => ExprValue._(ExprKind.boolean, null, null, b);

  bool get isNull => kind == ExprKind.nul;

  Dec get asNumber => kind == ExprKind.number
      ? _num!
      : throw ExprEvaluationException('Expected a number, got ${kind.name}.');

  String get asString => kind == ExprKind.string
      ? _str!
      : throw ExprEvaluationException('Expected a string, got ${kind.name}.');

  bool get asBoolean => kind == ExprKind.boolean
      ? _bool!
      : throw ExprEvaluationException('Expected a boolean, got ${kind.name}.');

  /// Coercion where a boolean is required. Null becomes FALSE: a rule that
  /// cannot yet be evaluated must not block an operator from submitting a
  /// round.
  bool toBooleanOrFalse() => switch (kind) {
        ExprKind.boolean => _bool!,
        ExprKind.nul => false,
        _ => throw ExprEvaluationException(
            'Expected a boolean condition, got ${kind.name}.'),
      };

  /// Canonical rendering, matching the KCF number rules so a computed value
  /// reads identically wherever it was produced.
  String render() => switch (kind) {
        ExprKind.nul => 'null',
        ExprKind.boolean => _bool! ? 'true' : 'false',
        ExprKind.string => _str!,
        ExprKind.number => _num!.toString(),
      };

  bool valueEquals(ExprValue other) {
    if (kind != other.kind) return false;
    return switch (kind) {
      ExprKind.nul => true,
      ExprKind.number => _num! == other._num!,
      ExprKind.string => _str == other._str,
      ExprKind.boolean => _bool == other._bool,
    };
  }

  @override
  String toString() => '${kind.name}:${render()}';
}

/// Everything an expression can read. Deliberately narrow: the language has no
/// I/O, so this is the complete boundary with the outside world.
abstract interface class ExprContext {
  /// [member] is `value`, `breach_level` or `isBlank`.
  ExprValue parameter(String code, String member);

  /// [root] is `asset`, `shift` or `entry`.
  ExprValue scalar(String root, String member);

  /// The n-th previous recorded value. Needs a database read, which is why
  /// any expression calling it is marked [KeelExpression.requiresServer].
  ExprValue prior(String code, int n);

  /// Server-supplied clock, so an expression evaluates identically on the
  /// server and on a device whose clock has drifted.
  DateTime get now;
}

/// Context for a device holding an expression that turned out to need the
/// server. Reaching [prior] here is a caller bug, not something to paper over
/// with null.
final class ServerOnlyUnavailable implements ExprContext {
  final ExprContext inner;
  ServerOnlyUnavailable(this.inner);

  @override
  ExprValue parameter(String code, String member) => inner.parameter(code, member);
  @override
  ExprValue scalar(String root, String member) => inner.scalar(root, member);
  @override
  DateTime get now => inner.now;

  @override
  ExprValue prior(String code, int n) => throw ExprEvaluationException(
      'prior($code, $n) requires the server. This expression should have been '
      'deferred as PENDING_SERVER_VALIDATION rather than evaluated here.');
}

// ============================================================== lexer

enum _TokType { number, string, ident, punct, end }

final class _Token {
  final _TokType type;
  final String text;
  final int pos;
  final Dec? num;
  const _Token(this.type, this.text, this.pos, [this.num]);
}

final class _Lexer {
  final String s;
  int i = 0;
  _Lexer(this.s);

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
  static bool _isAlpha(int c) =>
      (c >= 0x41 && c <= 0x5a) || (c >= 0x61 && c <= 0x7a) || c == 0x5f;

  List<_Token> tokenize() {
    final out = <_Token>[];
    while (true) {
      while (i < s.length && s[i].trim().isEmpty) {
        i++;
      }
      if (i >= s.length) {
        out.add(_Token(_TokType.end, '', i));
        return out;
      }
      final start = i;
      final c = s.codeUnitAt(i);

      if (_isDigit(c) ||
          (s[i] == '.' && i + 1 < s.length && _isDigit(s.codeUnitAt(i + 1)))) {
        out.add(_number(start));
      } else if (s[i] == "'" || s[i] == '"') {
        out.add(_string(start));
      } else if (_isAlpha(c)) {
        while (i < s.length &&
            (_isAlpha(s.codeUnitAt(i)) || _isDigit(s.codeUnitAt(i)))) {
          i++;
        }
        out.add(_Token(_TokType.ident, s.substring(start, i), start));
      } else {
        out.add(_punct(start));
      }
    }
  }

  _Token _number(int start) {
    while (i < s.length && _isDigit(s.codeUnitAt(i))) {
      i++;
    }
    if (i < s.length && s[i] == '.') {
      i++;
      while (i < s.length && _isDigit(s.codeUnitAt(i))) {
        i++;
      }
    }
    // No exponent syntax: it invites a floating-point mental model, and every
    // value this language sees is a plant reading, not a physics constant.
    if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
      throw ExprCompileException(
          'Exponent notation is not supported (position $start).');
    }
    final text = s.substring(start, i);
    return _Token(_TokType.number, text, start, Dec.parse(text));
  }

  _Token _string(int start) {
    final quote = s[i];
    i++;
    final sb = StringBuffer();
    while (true) {
      if (i >= s.length) {
        throw ExprCompileException('Unterminated string starting at $start.');
      }
      final c = s[i++];
      if (c == quote) break;
      if (c != r'\') {
        sb.write(c);
        continue;
      }
      if (i >= s.length) {
        throw ExprCompileException('Unterminated escape at ${i - 1}.');
      }
      final e = s[i++];
      switch (e) {
        case r'\':
          sb.write(r'\');
        case "'":
          sb.write("'");
        case '"':
          sb.write('"');
        case 'n':
          sb.write('\n');
        case 't':
          sb.write('\t');
        case 'r':
          sb.write('\r');
        default:
          throw ExprCompileException("Unknown escape '\\$e' at ${i - 1}.");
      }
    }
    return _Token(_TokType.string, sb.toString(), start);
  }

  _Token _punct(int start) {
    if (i + 1 < s.length) {
      final two = s.substring(i, i + 2);
      if (two == '==' || two == '!=' || two == '<=' || two == '>=') {
        i += 2;
        return _Token(_TokType.punct, two, start);
      }
    }
    final c = s[i];
    if ('+-*/%<>?:(),.'.contains(c)) {
      i++;
      return _Token(_TokType.punct, c, start);
    }
    // '=' alone is the classic slip; say so rather than "unexpected character".
    if (c == '=') {
      throw ExprCompileException(
          "'=' is not an operator at position $start; use '==' for comparison.");
    }
    throw ExprCompileException("Unexpected character '$c' at position $start.");
  }
}

// ================================================================ AST

sealed class _Node {
  const _Node();
}

final class _Literal extends _Node {
  final ExprValue value;
  const _Literal(this.value);
}

final class _Ref extends _Node {
  final String root;
  final String? name;
  final String member;
  const _Ref(this.root, this.name, this.member);
}

final class _Unary extends _Node {
  final String op;
  final _Node operand;
  const _Unary(this.op, this.operand);
}

final class _Binary extends _Node {
  final String op;
  final _Node left;
  final _Node right;
  const _Binary(this.op, this.left, this.right);
}

final class _Ternary extends _Node {
  final _Node cond;
  final _Node ifTrue;
  final _Node ifFalse;
  const _Ternary(this.cond, this.ifTrue, this.ifFalse);
}

final class _Call extends _Node {
  final String name;
  final List<_Node> args;
  const _Call(this.name, this.args);
}

// ============================================================== parser

const _compareOps = ['==', '!=', '<', '<=', '>', '>='];

final class _Parser {
  final List<_Token> t;
  int i = 0;
  _Parser(this.t);

  _Token get cur => t[i];
  bool _isPunct(String x) => cur.type == _TokType.punct && cur.text == x;
  bool _isIdent(String x) => cur.type == _TokType.ident && cur.text == x;

  void _expect(String p) {
    if (!_isPunct(p)) {
      throw ExprCompileException(
          "Expected '$p' at position ${cur.pos}, found '${cur.text}'.");
    }
    i++;
  }

  _Node parseAll() {
    final n = _expr();
    if (cur.type != _TokType.end) {
      throw ExprCompileException(
          "Unexpected trailing input '${cur.text}' at position ${cur.pos}.");
    }
    return n;
  }

  _Node _expr() => _ternary();

  _Node _ternary() {
    final cond = _or();
    if (!_isPunct('?')) return cond;
    i++;
    final a = _expr();
    _expect(':');
    final b = _expr();
    return _Ternary(cond, a, b);
  }

  _Node _or() {
    var left = _and();
    while (_isIdent('or')) {
      i++;
      left = _Binary('or', left, _and());
    }
    return left;
  }

  _Node _and() {
    var left = _not();
    while (_isIdent('and')) {
      i++;
      left = _Binary('and', left, _not());
    }
    return left;
  }

  _Node _not() {
    if (_isIdent('not')) {
      i++;
      return _Unary('not', _not());
    }
    return _comparison();
  }

  _Node _comparison() {
    final left = _additive();
    if (cur.type != _TokType.punct || !_compareOps.contains(cur.text)) {
      return left;
    }
    final op = cur.text;
    final pos = cur.pos;
    i++;
    final right = _additive();
    // Non-associative on purpose: `a < b < c` reads as mathematics but would
    // evaluate as `(a < b) < c`, comparing a boolean to a number.
    if (cur.type == _TokType.punct && _compareOps.contains(cur.text)) {
      throw ExprCompileException(
          'Comparison operators cannot be chained (position $pos). '
          "Write 'a $op b and b ${cur.text} c' instead.");
    }
    return _Binary(op, left, right);
  }

  _Node _additive() {
    var left = _multiplicative();
    while (_isPunct('+') || _isPunct('-')) {
      final op = cur.text;
      i++;
      left = _Binary(op, left, _multiplicative());
    }
    return left;
  }

  _Node _multiplicative() {
    var left = _unary();
    while (_isPunct('*') || _isPunct('/') || _isPunct('%')) {
      final op = cur.text;
      i++;
      left = _Binary(op, left, _unary());
    }
    return left;
  }

  _Node _unary() {
    if (_isPunct('-')) {
      i++;
      return _Unary('-', _unary());
    }
    return _primary();
  }

  _Node _primary() {
    final tok = cur;
    if (tok.type == _TokType.number) {
      i++;
      return _Literal(ExprValue.number(tok.num!));
    }
    if (tok.type == _TokType.string) {
      i++;
      return _Literal(ExprValue.string(tok.text));
    }
    if (_isPunct('(')) {
      i++;
      final inner = _expr();
      _expect(')');
      return inner;
    }
    if (tok.type != _TokType.ident) {
      throw ExprCompileException(
          "Unexpected '${tok.text}' at position ${tok.pos}.");
    }
    switch (tok.text) {
      case 'true':
        i++;
        return _Literal(ExprValue.boolean(true));
      case 'false':
        i++;
        return _Literal(ExprValue.boolean(false));
      case 'null':
        i++;
        return const _Literal(ExprValue.nul);
    }
    i++;
    if (_isPunct('(')) {
      i++;
      final args = <_Node>[];
      if (!_isPunct(')')) {
        args.add(_expr());
        while (_isPunct(',')) {
          i++;
          args.add(_expr());
        }
      }
      _expect(')');
      return _Call(tok.text, args);
    }
    return _reference(tok);
  }

  _Node _reference(_Token root) {
    final parts = <String>[];
    while (_isPunct('.')) {
      i++;
      if (cur.type != _TokType.ident) {
        throw ExprCompileException(
            "Expected a name after '.' at position ${cur.pos}.");
      }
      parts.add(cur.text);
      i++;
    }
    switch (root.text) {
      case 'p':
        if (parts.length == 1) return _Ref('p', parts[0], 'value');
        if (parts.length == 2) return _Ref('p', parts[0], parts[1]);
        throw ExprCompileException(
            "'p' takes a parameter code and an optional member (position ${root.pos}).");
      case 'asset':
      case 'shift':
      case 'entry':
        if (parts.length == 1) return _Ref(root.text, null, parts[0]);
        throw ExprCompileException(
            "'${root.text}' takes exactly one member (position ${root.pos}).");
      default:
        throw ExprCompileException(
            "Unknown identifier '${root.text}' at position ${root.pos}.");
    }
  }
}

// =========================================================== evaluator

final class _Evaluator {
  final ExprContext ctx;
  _Evaluator(this.ctx);

  ExprValue eval(_Node n) => switch (n) {
        _Literal(:final value) => value,
        _Ref() => _ref(n),
        _Unary() => _unary(n),
        _Binary() => _binary(n),
        _Ternary(:final cond, :final ifTrue, :final ifFalse) =>
          eval(cond).toBooleanOrFalse() ? eval(ifTrue) : eval(ifFalse),
        _Call() => _call(n),
      };

  ExprValue _ref(_Ref r) =>
      r.root == 'p' ? ctx.parameter(r.name!, r.member) : ctx.scalar(r.root, r.member);

  ExprValue _unary(_Unary u) {
    final v = eval(u.operand);
    if (u.op == '-') {
      return v.isNull ? ExprValue.nul : ExprValue.number(-v.asNumber);
    }
    // not: three-valued. `not null` is null, not true.
    return v.isNull ? ExprValue.nul : ExprValue.boolean(!v.asBoolean);
  }

  ExprValue _binary(_Binary b) {
    if (b.op == 'and' || b.op == 'or') {
      final l = eval(b.left);
      if (!l.isNull) {
        final lb = l.asBoolean;
        if (b.op == 'and' && !lb) return ExprValue.boolean(false);
        if (b.op == 'or' && lb) return ExprValue.boolean(true);
      }
      final r = eval(b.right);
      if (l.isNull && r.isNull) return ExprValue.nul;
      if (l.isNull) {
        final rb = r.asBoolean;
        if (b.op == 'and') return rb ? ExprValue.nul : ExprValue.boolean(false);
        return rb ? ExprValue.boolean(true) : ExprValue.nul;
      }
      return r.isNull ? ExprValue.nul : ExprValue.boolean(r.asBoolean);
    }

    final a = eval(b.left);
    final c = eval(b.right);

    // Every other operator propagates null. Comparison with null yields NULL,
    // not false: "unknown" and "not equal" are different facts.
    if (a.isNull || c.isNull) return ExprValue.nul;

    switch (b.op) {
      case '+':
        if (a.kind == ExprKind.string || c.kind == ExprKind.string) {
          return ExprValue.string(_concat(a) + _concat(c));
        }
        return ExprValue.number(a.asNumber + c.asNumber);
      case '-':
        return ExprValue.number(a.asNumber - c.asNumber);
      case '*':
        return ExprValue.number(a.asNumber * c.asNumber);
      case '/':
        if (c.asNumber.isZero) {
          throw ExprEvaluationException('Division by zero.');
        }
        return ExprValue.number(a.asNumber.divide(c.asNumber, kDivisionScale));
      case '%':
        if (c.asNumber.isZero) {
          throw ExprEvaluationException('Division by zero.');
        }
        return ExprValue.number(a.asNumber.remainder(c.asNumber));
      case '==':
        return ExprValue.boolean(a.valueEquals(c));
      case '!=':
        return ExprValue.boolean(!a.valueEquals(c));
      case '<':
      case '<=':
      case '>':
      case '>=':
        final cmp = _compare(a, c);
        return ExprValue.boolean(switch (b.op) {
          '<' => cmp < 0,
          '<=' => cmp <= 0,
          '>' => cmp > 0,
          _ => cmp >= 0,
        });
    }
    throw ExprEvaluationException("Unknown operator '${b.op}'.");
  }

  static String _concat(ExprValue v) =>
      v.kind == ExprKind.string ? v.asString : v.render();

  static int _compare(ExprValue a, ExprValue b) {
    if (a.kind != b.kind) {
      throw ExprEvaluationException(
          'Cannot compare ${a.kind.name} with ${b.kind.name}.');
    }
    return switch (a.kind) {
      ExprKind.number => a.asNumber.compareTo(b.asNumber),
      ExprKind.string => a.asString.compareTo(b.asString),
      _ => throw ExprEvaluationException('${a.kind.name} values are not ordered.'),
    };
  }

  ExprValue _call(_Call c) {
    if (c.name == 'prior') {
      if (c.args.length != 2) {
        throw ExprEvaluationException('prior(p.<code>, n) takes exactly 2 arguments.');
      }
      final first = c.args[0];
      if (first is! _Ref || first.root != 'p') {
        throw ExprEvaluationException(
            "prior()'s first argument must be a parameter reference.");
      }
      final back = eval(c.args[1]);
      if (back.isNull) return ExprValue.nul;
      return ctx.prior(first.name!, int.parse(back.asNumber.round().toString()));
    }

    final a = c.args.map(eval).toList();

    switch (c.name) {
      case 'abs':
        return _unary1(a, (v) => v.abs);
      case 'floor':
        return _unary1(a, (v) => v.floor());
      case 'ceil':
        return _unary1(a, (v) => v.ceil());
      case 'round':
        if (a.length != 1 && a.length != 2) {
          throw ExprEvaluationException('round(n) or round(n, places).');
        }
        if (a[0].isNull) return ExprValue.nul;
        final places = a.length == 2 && !a[1].isNull
            ? int.parse(a[1].asNumber.round().toString())
            : 0;
        return ExprValue.number(a[0].asNumber.round(places));
      case 'min':
        return _aggregate(a, (xs) => xs.reduce((p, q) => p < q ? p : q));
      case 'max':
        return _aggregate(a, (xs) => xs.reduce((p, q) => p > q ? p : q));
      case 'sum':
        return _aggregate(a, (xs) => xs.reduce((p, q) => p + q));
      case 'avg':
        return _aggregate(
            a,
            (xs) => xs
                .reduce((p, q) => p + q)
                .divide(Dec.fromInt(xs.length), kDivisionScale));
      case 'count':
        return ExprValue.number(
            Dec.fromInt(a.where((v) => !v.isNull).length));
      case 'coalesce':
        for (final v in a) {
          if (!v.isNull) return v;
        }
        return ExprValue.nul;
      case 'isBlank':
        _arity(a, 1, c.name);
        return ExprValue.boolean(a[0].isNull ||
            (a[0].kind == ExprKind.string && a[0].asString.isEmpty));
      case 'contains':
        _arity(a, 2, c.name);
        if (a[0].isNull || a[1].isNull) return ExprValue.nul;
        return ExprValue.boolean(a[0].asString.contains(a[1].asString));
      case 'matches':
        _arity(a, 2, c.name);
        if (a[0].isNull || a[1].isNull) return ExprValue.nul;
        return ExprValue.boolean(_matchesAnchored(a[0].asString, a[1].asString));
      case 'daysBetween':
        return _between(a, c.name, 86400);
      case 'hoursBetween':
        return _between(a, c.name, 3600);
      case 'now':
        _arity(a, 0, c.name);
        return ExprValue.string(_formatUtc(ctx.now));
    }
    throw ExprEvaluationException("Unknown function '${c.name}'.");
  }

  static void _arity(List<ExprValue> a, int n, String name) {
    if (a.length != n) {
      throw ExprEvaluationException(
          '$name() takes exactly $n argument(s), got ${a.length}.');
    }
  }

  static ExprValue _unary1(List<ExprValue> a, Dec Function(Dec) f) {
    if (a.length != 1) {
      throw ExprEvaluationException('Expected exactly 1 argument.');
    }
    return a[0].isNull ? ExprValue.nul : ExprValue.number(f(a[0].asNumber));
  }

  /// Nulls are skipped, not treated as zero: avg of two readings where one was
  /// never taken is the one reading, not half of it.
  static ExprValue _aggregate(List<ExprValue> a, Dec Function(List<Dec>) f) {
    final nums = a.where((v) => !v.isNull).map((v) => v.asNumber).toList();
    return nums.isEmpty ? ExprValue.nul : ExprValue.number(f(nums));
  }

  static ExprValue _between(List<ExprValue> a, String name, int secondsPerUnit) {
    _arity(a, 2, name);
    if (a[0].isNull || a[1].isNull) return ExprValue.nul;
    final from = _parseTimestamp(a[0].asString, name);
    final to = _parseTimestamp(a[1].asString, name);
    // Microseconds through exact decimal, never a double.
    final micros = Dec.fromInt(to.difference(from).inMicroseconds);
    final perUnit = Dec.fromInt(secondsPerUnit) * Dec.fromInt(1000000);
    return ExprValue.number(micros.divide(perUnit, kDivisionScale));
  }

  static DateTime _parseTimestamp(String s, String fn) {
    try {
      return DateTime.parse(s).toUtc();
    } on FormatException {
      throw ExprEvaluationException("$fn(): '$s' is not an RFC 3339 timestamp.");
    }
  }

  static String _formatUtc(DateTime d) {
    final u = d.toUtc();
    String p(int v, [int w = 2]) => v.toString().padLeft(w, '0');
    return '${p(u.year, 4)}-${p(u.month)}-${p(u.day)}T'
        '${p(u.hour)}:${p(u.minute)}:${p(u.second)}Z';
  }

  /// Anchored matching over the restricted pattern subset.
  ///
  /// The pattern is validated here as well as at compile time, because a
  /// pattern can in principle be computed rather than written as a literal.
  /// No timeout is needed: the subset cannot backtrack exponentially, and a
  /// timeout would make the result depend on machine speed — which Dart could
  /// not express anyway, guaranteeing divergence from .NET.
  static bool _matchesAnchored(String input, String pattern) {
    PatternGuard.validate(pattern);
    try {
      return RegExp('^(?:$pattern)\$').hasMatch(input);
    } on FormatException catch (e) {
      throw ExprEvaluationException(
          "matches(): invalid pattern '$pattern': ${e.message}");
    }
  }
}

// ============================================================= facade

final class KeelExpression {
  static const int version = 1;

  final String source;
  final _Node _root;
  final Set<String> referencedParameters;

  /// True when the expression calls `prior()`, which needs a database read.
  /// A device must NOT quietly skip such a rule: the entry syncs as
  /// PENDING_SERVER_VALIDATION and is checked on arrival.
  final bool requiresServer;

  KeelExpression._(this.source, this._root, this.referencedParameters,
      this.requiresServer);

  static const _knownFunctions = {
    'abs', 'floor', 'ceil', 'round', 'min', 'max', 'sum', 'avg', 'count',
    'coalesce', 'isBlank', 'contains', 'matches', 'daysBetween', 'hoursBetween',
    'prior', 'now',
  };

  static const _parameterMembers = {'value', 'breach_level', 'isBlank'};

  /// [knownParameterCodes] turns an unknown code into a compile error. Template
  /// validation must always supply it: a typo would otherwise produce a rule
  /// that never fires, in a plant, for years.
  static KeelExpression compile(String source,
      {Set<String>? knownParameterCodes}) {
    if (source.trim().isEmpty) {
      throw ExprCompileException('Expression is empty.');
    }
    final root = _Parser(_Lexer(source).tokenize()).parseAll();

    final refs = <String>{};
    var requiresServer = false;

    void walk(_Node n) {
      switch (n) {
        case _Ref(root: 'p', :final name, :final member):
          refs.add(name!);
          if (!_parameterMembers.contains(member)) {
            throw ExprCompileException(
                "Unknown parameter member '$member'. Valid: "
                '${(_parameterMembers.toList()..sort()).join(', ')}.');
          }
        case _Ref(:final root, :final member):
          _validateScalar(root, member);
        case _Unary(:final operand):
          walk(operand);
        case _Binary(:final left, :final right):
          walk(left);
          walk(right);
        case _Ternary(:final cond, :final ifTrue, :final ifFalse):
          walk(cond);
          walk(ifTrue);
          walk(ifFalse);
        case _Call(:final name, :final args):
          if (!_knownFunctions.contains(name)) {
            throw ExprCompileException("Unknown function '$name'.");
          }
          if (name == 'prior') requiresServer = true;
          // Validate a literal matches() pattern now, so an unsafe pattern is
          // caught when the template is authored rather than when an operator
          // is halfway through a round.
          if (name == 'matches' && args.length == 2) {
            final second = args[1];
            if (second is _Literal && second.value.kind == ExprKind.string) {
              PatternGuard.validate(second.value.asString);
            }
          }
          args.forEach(walk);
        case _Literal():
          break;
      }
    }

    walk(root);

    if (knownParameterCodes != null) {
      final unknown = refs.where((r) => !knownParameterCodes.contains(r)).toList()
        ..sort();
      if (unknown.isNotEmpty) {
        throw ExprCompileException(
            'Unknown parameter code(s): ${unknown.join(', ')}. A typo here '
            'would produce a rule that never fires, so it is rejected at '
            'compile time.');
      }
    }

    return KeelExpression._(source, root, refs, requiresServer);
  }

  static void _validateScalar(String root, String member) {
    final valid = switch (root) {
      'asset' => const ['code', 'type', 'criticality'],
      'shift' => const ['code'],
      'entry' => const ['observed_at'],
      _ => throw ExprCompileException("Unknown reference root '$root'."),
    };
    if (!valid.contains(member)) {
      throw ExprCompileException(
          "Unknown member '$root.$member'. Valid: "
          '${valid.map((v) => '$root.$v').join(', ')}.');
    }
  }

  ExprValue evaluate(ExprContext context) => _Evaluator(context).eval(_root);

  /// Evaluates as a condition, coercing null to false. The entry point for
  /// visibleWhen, requiredWhen and exception rules.
  bool evaluateCondition(ExprContext context) =>
      evaluate(context).toBooleanOrFalse();

  @override
  String toString() => source;
}
