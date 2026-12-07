// [custom:remote-agents]
// Shared RFC 4122 UUID v4 generator required by ds-harness-remote's strict Zod
// schemas (`z.string().uuid()` for transferId, and recommended for streamId).

import 'dart:math';

final Random _uuidRandom = Random.secure();

/// Generates a lowercase RFC 4122 version-4 UUID string, e.g.
/// `550e8400-e29b-41d4-a716-446655440000`.
String generateRemoteUuidV4([Random? rng]) {
  final r = rng ?? _uuidRandom;
  final bytes = List<int>.generate(16, (_) => r.nextInt(256), growable: false);
  bytes[6] = (bytes[6] & 0x0f) | 0x40; // version 4
  bytes[8] = (bytes[8] & 0x3f) | 0x80; // variant 10xx

  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-'
      '${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-'
      '${hex.substring(16, 20)}-'
      '${hex.substring(20, 32)}';
}
