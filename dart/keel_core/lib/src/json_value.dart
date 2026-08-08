/// A JSON value model that preserves the *raw text* of numbers.
///
/// Dart's `jsonDecode` parses JSON numbers into `int` or `double`. A double
/// would silently destroy `0.1000000000000000055511151231257827` — the exact
/// precision the canonical form exists to protect. Nothing in this file may
/// convert a number to `double`, ever.
library;

import 'dart:convert';

sealed class JsonValue {
  const JsonValue();
}

final class JsonNull extends JsonValue {
  const JsonNull();
}

final class JsonBool extends JsonValue {
  final bool value;
  const JsonBool(this.value);
}

/// A number, kept as the literal characters that appeared in the document.
final class JsonNumber extends JsonValue {
  final String raw;
  const JsonNumber(this.raw);
}

final class JsonString extends JsonValue {
  final String value;
  const JsonString(this.value);
}

final class JsonArray extends JsonValue {
  final List<JsonValue> items;
  const JsonArray(this.items);
}

/// Members are kept in document order and duplicates are preserved, so the
/// canonicaliser can reject them rather than silently choosing a winner.
final class JsonObject extends JsonValue {
  final List<MapEntry<String, JsonValue>> members;
  const JsonObject(this.members);
}

class JsonParseException implements Exception {
  final String message;
  final int offset;
  JsonParseException(this.message, this.offset);
  @override
  String toString() => 'JsonParseException at $offset: $message';
}

/// Minimal recursive-descent JSON reader.
///
/// Deliberately hand-written rather than wrapping `jsonDecode`: the whole
/// point is to keep number literals as text, and the standalone offline
/// verifier needs a reader it fully controls anyway.
final class JsonReader {
  final String _s;
  int _i = 0;

  JsonReader(this._s);

  static JsonValue parse(String source) {
    final r = JsonReader(source);
    r._skipWs();
    final v = r._value();
    r._skipWs();
    if (r._i != r._s.length) {
      throw JsonParseException('trailing content', r._i);
    }
    return v;
  }

  void _skipWs() {
    while (_i < _s.length) {
      final c = _s.codeUnitAt(_i);
      if (c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d) {
        _i++;
      } else {
        break;
      }
    }
  }

  Never _fail(String msg) => throw JsonParseException(msg, _i);

  JsonValue _value() {
    if (_i >= _s.length) _fail('unexpected end of input');
    final c = _s[_i];
    switch (c) {
      case '{':
        return _object();
      case '[':
        return _array();
      case '"':
        return JsonString(_string());
      case 't':
        _literal('true');
        return const JsonBool(true);
      case 'f':
        _literal('false');
        return const JsonBool(false);
      case 'n':
        _literal('null');
        return const JsonNull();
      default:
        return JsonNumber(_number());
    }
  }

  void _literal(String word) {
    if (!_s.startsWith(word, _i)) _fail("expected '$word'");
    _i += word.length;
  }

  JsonValue _object() {
    _i++; // {
    final members = <MapEntry<String, JsonValue>>[];
    _skipWs();
    if (_i < _s.length && _s[_i] == '}') {
      _i++;
      return JsonObject(members);
    }
    while (true) {
      _skipWs();
      if (_i >= _s.length || _s[_i] != '"') _fail('expected a member name');
      final name = _string();
      _skipWs();
      if (_i >= _s.length || _s[_i] != ':') _fail("expected ':'");
      _i++;
      _skipWs();
      members.add(MapEntry(name, _value()));
      _skipWs();
      if (_i >= _s.length) _fail('unterminated object');
      if (_s[_i] == ',') {
        _i++;
        continue;
      }
      if (_s[_i] == '}') {
        _i++;
        return JsonObject(members);
      }
      _fail("expected ',' or '}'");
    }
  }

  JsonValue _array() {
    _i++; // [
    final items = <JsonValue>[];
    _skipWs();
    if (_i < _s.length && _s[_i] == ']') {
      _i++;
      return JsonArray(items);
    }
    while (true) {
      _skipWs();
      items.add(_value());
      _skipWs();
      if (_i >= _s.length) _fail('unterminated array');
      if (_s[_i] == ',') {
        _i++;
        continue;
      }
      if (_s[_i] == ']') {
        _i++;
        return JsonArray(items);
      }
      _fail("expected ',' or ']'");
    }
  }

  String _string() {
    _i++; // opening quote
    final sb = StringBuffer();
    while (true) {
      if (_i >= _s.length) _fail('unterminated string');
      final c = _s[_i];
      if (c == '"') {
        _i++;
        return sb.toString();
      }
      if (c != r'\') {
        sb.write(c);
        _i++;
        continue;
      }
      _i++; // backslash
      if (_i >= _s.length) _fail('unterminated escape');
      final e = _s[_i++];
      switch (e) {
        case '"':
          sb.write('"');
        case r'\':
          sb.write(r'\');
        case '/':
          sb.write('/');
        case 'b':
          sb.writeCharCode(0x08);
        case 'f':
          sb.writeCharCode(0x0c);
        case 'n':
          sb.write('\n');
        case 'r':
          sb.write('\r');
        case 't':
          sb.write('\t');
        case 'u':
          if (_i + 4 > _s.length) _fail('truncated \\u escape');
          final hex = _s.substring(_i, _i + 4);
          final code = int.tryParse(hex, radix: 16);
          if (code == null) _fail('bad \\u escape "$hex"');
          _i += 4;
          // Surrogate pairs are written as two code units, which is exactly
          // how Dart stores them internally.
          sb.writeCharCode(code);
        default:
          _fail('unknown escape "\\$e"');
      }
    }
  }

  /// Consumes a JSON number and returns its literal text, unconverted.
  String _number() {
    final start = _i;
    if (_i < _s.length && _s[_i] == '-') _i++;
    var digits = 0;
    while (_i < _s.length && _isDigit(_s.codeUnitAt(_i))) {
      _i++;
      digits++;
    }
    if (digits == 0) _fail('expected a number');
    if (_i < _s.length && _s[_i] == '.') {
      _i++;
      var frac = 0;
      while (_i < _s.length && _isDigit(_s.codeUnitAt(_i))) {
        _i++;
        frac++;
      }
      if (frac == 0) _fail('expected digits after the decimal point');
    }
    if (_i < _s.length && (_s[_i] == 'e' || _s[_i] == 'E')) {
      _i++;
      if (_i < _s.length && (_s[_i] == '+' || _s[_i] == '-')) _i++;
      var exp = 0;
      while (_i < _s.length && _isDigit(_s.codeUnitAt(_i))) {
        _i++;
        exp++;
      }
      if (exp == 0) _fail('expected digits in the exponent');
    }
    return _s.substring(start, _i);
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
}

/// Convenience for reading a fixture file whose numbers do not need
/// preserving (test scaffolding, not canonical data).
Map<String, dynamic> decodeLoosely(String source) =>
    jsonDecode(source) as Map<String, dynamic>;
