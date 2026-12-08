import 'dart:convert';

/// Returns a stable 64-bit FNV-1a hash of [value] as 16 hex characters.
///
/// Used for file names and identity checks that must stay the same across
/// launches. It is not a cryptographic hash.
String stableHash(String value) {
  final offsetBasis = BigInt.parse('cbf29ce484222325', radix: 16);
  final prime = BigInt.parse('100000001b3', radix: 16);
  final mask = BigInt.parse('ffffffffffffffff', radix: 16);
  var hash = offsetBasis;
  for (final byte in utf8.encode(value)) {
    hash = ((hash ^ BigInt.from(byte)) * prime) & mask;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}
