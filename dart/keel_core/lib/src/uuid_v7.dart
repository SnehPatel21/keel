import 'dart:math';

/// UUIDv7: a 48-bit big-endian millisecond timestamp, then randomness.
///
/// Client-generated on purpose. A device offline for a week has to mint
/// identifiers that stay unique and time-ordered without asking anybody, and
/// the id is what makes an operation idempotent on the server -- the whole
/// sync protocol is `insert ... on conflict (id) do nothing`, which gives
/// exactly-once semantics over an at-least-once transport in one statement.
///
/// Time-ordered matters beyond tidiness: it keeps the server's index writes
/// sequential, and it means an outbox sorted by id is in the order things
/// happened even after the device clock has been corrected.
class UuidV7 {
  UuidV7._();

  static final Random _random = Random.secure();

  /// [at] is only for tests; production callers pass nothing.
  static String generate({DateTime? at}) {
    final ms = (at ?? DateTime.now().toUtc()).millisecondsSinceEpoch;
    final bytes = List<int>.filled(16, 0);

    // 48-bit timestamp, big-endian.
    bytes[0] = (ms >> 40) & 0xFF;
    bytes[1] = (ms >> 32) & 0xFF;
    bytes[2] = (ms >> 24) & 0xFF;
    bytes[3] = (ms >> 16) & 0xFF;
    bytes[4] = (ms >> 8) & 0xFF;
    bytes[5] = ms & 0xFF;

    for (var i = 6; i < 16; i++) {
      bytes[i] = _random.nextInt(256);
    }

    // Version 7, variant RFC 4122.
    bytes[6] = (bytes[6] & 0x0F) | 0x70;
    bytes[8] = (bytes[8] & 0x3F) | 0x80;

    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  /// The millisecond timestamp a v7 identifier carries. Used to sort an
  /// outbox by when things actually happened.
  static int timestampMs(String uuid) {
    final hex = uuid.replaceAll('-', '');
    if (hex.length != 32) {
      throw ArgumentError.value(uuid, 'uuid', 'not a UUID');
    }
    return int.parse(hex.substring(0, 12), radix: 16);
  }
}
