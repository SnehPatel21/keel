/// Keel Canonical Form (KCF) v1 — Dart implementation.
///
/// Normative spec: `spec/canonicalisation.md`.
/// Conformance fixture: `spec/canon-conformance.json`, which this
/// implementation, the PostgreSQL one (`keel.kcf()`) and the .NET one must all
/// pass byte-for-byte.
///
/// Written from the specification, not translated from the C#. Two
/// implementations derived from each other would prove nothing about the
/// specification — which is the only thing the offline verifier can rely on.
library;

import 'dart:convert';

import 'json_value.dart';

class KeelCanonicalException implements Exception {
  final String message;
  KeelCanonicalException(this.message);
  @override
  String toString() => 'KeelCanonicalException: $message';
}

final class KeelCanonical {
  static const int version = 1;

  /// Canonicalises a JSON document supplied as text.
  static String serializeSource(String json) => serialize(JsonReader.parse(json));

  /// Canonical UTF-8 bytes. This is what gets hashed or signed.
  static List<int> serializeToUtf8(JsonValue value) => _encodeUtf8(serialize(value));

  static String serialize(JsonValue value) {
    final sb = StringBuffer();
    _write(value, sb);
    return sb.toString();
  }

  static void _write(JsonValue v, StringBuffer sb) {
    switch (v) {
      case JsonNull():
        sb.write('null');
      case JsonBool(:final value):
        sb.write(value ? 'true' : 'false');
      case JsonNumber(:final raw):
        sb.write(normalizeNumber(raw));
      case JsonString(:final value):
        _writeString(value, sb);
      case JsonArray(:final items):
        sb.write('[');
        for (var i = 0; i < items.length; i++) {
          if (i > 0) sb.write(',');
          _write(items[i], sb); // order preserved
        }
        sb.write(']');
      case JsonObject(:final members):
        _writeObject(members, sb);
    }
  }

  static void _writeObject(
      List<MapEntry<String, JsonValue>> members, StringBuffer sb) {
    // Sort by raw UTF-8 bytes, unsigned. NOT by length, and NOT by UTF-16 code
    // unit: Dart's String.compareTo compares UTF-16 units, which disagrees
    // with UTF-8 byte order for astral-plane keys. That difference is exactly
    // where KCF departs from RFC 8785 and it is covered by a fixture case.
    final keyed = members
        .map((m) => (bytes: _encodeUtf8(m.key), entry: m))
        .toList()
      ..sort((a, b) => _compareBytes(a.bytes, b.bytes));

    for (var i = 1; i < keyed.length; i++) {
      if (_compareBytes(keyed[i - 1].bytes, keyed[i].bytes) == 0) {
        throw KeelCanonicalException(
            "duplicate object key '${keyed[i].entry.key}'. Canonicalisation must "
            'not choose a winner; reject the input instead.');
      }
    }

    sb.write('{');
    for (var i = 0; i < keyed.length; i++) {
      if (i > 0) sb.write(',');
      _writeString(keyed[i].entry.key, sb);
      sb.write(':');
      _write(keyed[i].entry.value, sb);
    }
    sb.write('}');
  }

  static int _compareBytes(List<int> a, List<int> b) {
    final n = a.length < b.length ? a.length : b.length;
    for (var i = 0; i < n; i++) {
      if (a[i] != b[i]) return a[i] < b[i] ? -1 : 1;
    }
    return a.length.compareTo(b.length);
  }

  static void _writeString(String s, StringBuffer sb) {
    sb.write('"');
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      switch (c) {
        case 0x22:
          sb.write(r'\"');
        case 0x5c:
          sb.write(r'\\');
        case 0x08:
          sb.write(r'\b');
        case 0x09:
          sb.write(r'\t');
        case 0x0a:
          sb.write(r'\n');
        case 0x0c:
          sb.write(r'\f');
        case 0x0d:
          sb.write(r'\r');
        default:
          if (c < 0x20) {
            sb.write('\\u${c.toRadixString(16).padLeft(4, '0')}');
          } else {
            // Everything else literal: solidus, DEL and all non-ASCII are
            // NOT escaped.
            sb.writeCharCode(c);
          }
      }
    }
    sb.write('"');
  }

  /// Exact decimal normalisation performed on the digit text.
  ///
  /// No binary floating point is involved at any point — not even
  /// `double.parse` for validation.
  static String normalizeNumber(String raw) {
    final s = raw.trim();
    if (s.isEmpty) throw KeelCanonicalException('empty number');

    var i = 0;
    var negative = false;
    if (i < s.length && s[i] == '+') {
      i++;
    } else if (i < s.length && s[i] == '-') {
      negative = true;
      i++;
    }

    final intPart = StringBuffer();
    while (i < s.length && _isDigit(s.codeUnitAt(i))) {
      intPart.writeCharCode(s.codeUnitAt(i));
      i++;
    }

    final fracPart = StringBuffer();
    if (i < s.length && s[i] == '.') {
      i++;
      while (i < s.length && _isDigit(s.codeUnitAt(i))) {
        fracPart.writeCharCode(s.codeUnitAt(i));
        i++;
      }
    }

    var exponent = 0;
    if (i < s.length && (s[i] == 'e' || s[i] == 'E')) {
      i++;
      var expNeg = false;
      if (i < s.length && (s[i] == '+' || s[i] == '-')) {
        expNeg = s[i] == '-';
        i++;
      }
      final expDigits = StringBuffer();
      while (i < s.length && _isDigit(s.codeUnitAt(i))) {
        expDigits.writeCharCode(s.codeUnitAt(i));
        i++;
      }
      if (expDigits.isEmpty) {
        throw KeelCanonicalException("malformed exponent in '$raw'");
      }
      // An exponent beyond this cannot be written as plain decimal in any
      // sane amount of memory, and cannot come from a PostgreSQL numeric.
      if (expDigits.length > 6) {
        throw KeelCanonicalException("exponent out of range in '$raw'");
      }
      exponent = int.parse(expDigits.toString());
      if (expNeg) exponent = -exponent;
    }

    if (i != s.length) throw KeelCanonicalException("malformed number '$raw'");

    final digits = '$intPart$fracPart';
    if (digits.isEmpty) throw KeelCanonicalException("no digits in '$raw'");

    var pointPos = intPart.length + exponent;

    // Zero has exactly one representation, and it is unsigned.
    if (!digits.split('').any((d) => d != '0')) return '0';

    String result;
    if (pointPos <= 0) {
      result = '0.${'0' * -pointPos}$digits';
    } else if (pointPos >= digits.length) {
      result = digits + '0' * (pointPos - digits.length);
    } else {
      result = '${digits.substring(0, pointPos)}.${digits.substring(pointPos)}';
    }

    if (result.contains('.')) {
      result = result.replaceFirst(RegExp(r'0+$'), '');
      if (result.endsWith('.')) result = result.substring(0, result.length - 1);
    }

    final dot = result.indexOf('.');
    var head = dot < 0 ? result : result.substring(0, dot);
    final tail = dot < 0 ? '' : result.substring(dot);
    head = head.replaceFirst(RegExp(r'^0+'), '');
    if (head.isEmpty) head = '0';
    result = head + tail;

    return negative ? '-$result' : result;
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  /// UTF-8 encoding that rejects lone surrogates instead of substituting
  /// U+FFFD. Corrupt input must fail loudly inside a mechanism whose purpose
  /// is proving data was not corrupted.
  static List<int> _encodeUtf8(String s) {
    for (var i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c >= 0xd800 && c <= 0xdbff) {
        final next = i + 1 < s.length ? s.codeUnitAt(i + 1) : 0;
        if (next < 0xdc00 || next > 0xdfff) {
          throw KeelCanonicalException(
              'lone high surrogate at index $i; input is not valid text');
        }
        i++;
      } else if (c >= 0xdc00 && c <= 0xdfff) {
        throw KeelCanonicalException(
            'lone low surrogate at index $i; input is not valid text');
      }
    }
    return utf8.encode(s);
  }
}
