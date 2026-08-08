/// Validates a `matches()` pattern against the safe subset defined in
/// `spec/keel-expr.md`.
///
/// This exists instead of an evaluation timeout. A timeout is not a
/// specification: it would make the result depend on machine speed, and Dart's
/// `RegExp` cannot express one at all, so relying on one guaranteed that the
/// .NET and Dart implementations would disagree. Restricting the grammar makes
/// matching linear, deterministic and identical everywhere, and moves the
/// failure to template approval where a human can act on it.
library;

import 'expr.dart' show ExprCompileException;

final class PatternGuard {
  static const int maxLength = 512;
  static const String _escapable = r'.*+?[]()|\^$-dDwWsS';

  /// Throws [ExprCompileException] if the pattern is outside the safe subset.
  static void validate(String pattern) {
    if (pattern.length > maxLength) {
      throw ExprCompileException(
          'matches(): pattern exceeds $maxLength characters.');
    }
    final p = _PatternParser(pattern);
    p.parseAlternation(0);
    p.expectEnd();
  }

  static bool isValid(String pattern) {
    try {
      validate(pattern);
      return true;
    } on ExprCompileException {
      return false;
    }
  }
}

/// Recursive-descent parser over the permitted grammar. Its only outputs are
/// "accepted" or a precise rejection; matching itself is still delegated to
/// the platform regex once the shape is known to be safe.
final class _PatternParser {
  final String s;
  int i = 0;
  _PatternParser(this.s);

  bool get eof => i >= s.length;
  String get cur => s[i];

  Never _fail(String why) =>
      throw ExprCompileException("matches(): $why at position $i in '$s'.");

  void expectEnd() {
    if (!eof) _fail("unexpected '$cur'");
  }

  /// Returns true when this branch contains a quantifier or an alternation,
  /// which is what makes it unsafe to quantify as a group.
  bool parseAlternation(int depth) {
    if (depth > 20) _fail('nesting is too deep');

    var risky = _parseConcat(depth);
    var alternated = false;

    while (!eof && cur == '|') {
      alternated = true;
      i++;
      risky = _parseConcat(depth) || risky;
    }

    return risky || alternated;
  }

  bool _parseConcat(int depth) {
    var risky = false;
    while (!eof && cur != '|' && cur != ')') {
      risky = _parseRepeat(depth) || risky;
    }
    return risky;
  }

  bool _parseRepeat(int depth) {
    final atomRisky = _parseAtom(depth);
    if (eof) return atomRisky;

    if (cur == '{') _fail('{n,m} repetition is not permitted');

    if (cur == '*' || cur == '+' || cur == '?') {
      // THE RULE: a quantifier may not be applied to a group containing a
      // quantifier or an alternation. (a+)+ and (a|aa)+ are the classic
      // exponential-backtracking shapes.
      if (atomRisky) {
        _fail('a quantifier may not be applied to a group containing a '
            'quantifier or an alternation (this is the shape that backtracks '
            'exponentially); rewrite it, e.g. (abc|def)+ as (abc)+|(def)+');
      }
      i++;
      if (!eof && (cur == '*' || cur == '+' || cur == '?')) {
        _fail('stacked quantifiers are not permitted');
      }
      return true; // this branch now contains a quantifier
    }

    return atomRisky;
  }

  /// Returns true when the atom is a group whose body is risky.
  bool _parseAtom(int depth) {
    if (eof) _fail('unexpected end of pattern');

    switch (cur) {
      case '(':
        i++;
        // Reject (?: (?= (?! (?< and every other inline construct.
        if (!eof && cur == '?') {
          _fail('group modifiers such as (?:, (?=, (?! are not permitted');
        }
        final inner = parseAlternation(depth + 1);
        if (eof || cur != ')') _fail('unterminated group');
        i++;
        return inner;

      case ')':
        _fail("unmatched ')'");

      case '[':
        _parseClass();
        return false;

      case '.':
      case '^':
      case r'$':
        i++;
        return false;

      case '*':
      case '+':
      case '?':
        _fail("'$cur' has nothing to repeat");

      case r'\':
        i++;
        if (eof) _fail('pattern ends with a backslash');
        if (!PatternGuard._escapable.contains(cur)) {
          _fail("'\\$cur' is not a permitted escape");
        }
        i++;
        return false;

      default:
        i++;
        return false;
    }
  }

  void _parseClass() {
    i++; // [
    if (!eof && cur == '^') i++;

    var items = 0;
    while (true) {
      if (eof) _fail('unterminated character class');
      if (cur == ']') {
        if (items == 0) _fail('empty character class');
        i++;
        return;
      }
      if (cur == '[') _fail('nested character classes are not permitted');

      if (cur == r'\') {
        i++;
        if (eof) _fail('character class ends with a backslash');
        if (!PatternGuard._escapable.contains(cur)) {
          _fail("'\\$cur' is not a permitted escape");
        }
      }
      i++;
      items++;

      // A range: the '-' is literal when it is the last character.
      if (!eof && cur == '-' && i + 1 < s.length && s[i + 1] != ']') {
        i++;
        if (cur == r'\') {
          i++;
          if (eof) _fail('character class ends with a backslash');
        }
        i++;
      }
    }
  }
}
