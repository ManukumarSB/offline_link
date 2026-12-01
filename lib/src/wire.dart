import 'dart:convert';

import 'package:flutter/services.dart';

import 'link_transport.dart';
import 'transport.dart';

/// Bonjour caps instance names at 63 bytes; " [xxxxxxxx]" takes 11.
const _maxNameBytes = 52;

/// The string we advertise: `"<name> [<id>]"`. Bonjour uses it as the
/// instance name and Wi-Fi Aware as service-specific info, so a peer's id and
/// name arrive with discovery and no extra round trip is needed.
String advertisedInfo(LocalInfo me) => '${_truncate(me.name)} [${me.id}]';

final _info = RegExp(r'^(.*) \[([0-9a-f]{8})\]$');
final _bareId = RegExp(r'^[0-9a-f]{8}$');

/// Parses [advertisedInfo] back into a sighting. BLE adverts only have room
/// for the bare id. Returns null for anything that isn't ours.
Sighting? parseInfo(String endpoint, String? info, {bool lost = false}) {
  if (info == null) return null;
  final m = _info.firstMatch(info);
  if (m != null) {
    return Sighting(
      endpoint: endpoint,
      id: m.group(2)!,
      name: m.group(1),
      lost: lost,
    );
  }
  if (_bareId.hasMatch(info)) {
    return Sighting(endpoint: endpoint, id: info, lost: lost);
  }
  return null;
}

String _truncate(String name) {
  final clean = name.replaceAll(RegExp(r'[\[\]\n\r]'), '').trim();
  if (utf8.encode(clean).length <= _maxNameBytes) return clean;
  final out = StringBuffer();
  var bytes = 0;
  for (final rune in clean.runes) {
    final size = utf8.encode(String.fromCharCode(rune)).length;
    if (bytes + size > _maxNameBytes) break;
    out.writeCharCode(rune);
    bytes += size;
  }
  return out.toString();
}

/// A 128-bit BLE service UUID derived from the service name, so different
/// apps don't even see each other's adverts. FNV-1a, twice with different
/// offsets; it only needs to spread well, not be secure.
String bleServiceUuid(String service) {
  final data = utf8.encode('offline_link/$service');
  final bytes = Uint8List(16)
    ..setAll(0, _fnv64(data, 0xcbf29ce4, 0x84222325))
    ..setAll(8, _fnv64(data, 0x84222325, 0xcbf29ce4));
  // Mark it as a version 4 / RFC 4122 variant UUID so tools display it right.
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

List<int> _fnv64(List<int> data, int hi, int lo) {
  // 64-bit FNV-1a kept in two 32-bit halves, so no intermediate overflows
  // and the offsets don't need 64-bit literals.
  for (final b in data) {
    lo ^= b;
    // Multiply by the FNV prime 0x100000001b3 = 2^40 + 0x1b3.
    final loTimes = lo * 0x1b3;
    final newLo = loTimes & 0xffffffff;
    final carry = (loTimes - newLo) ~/ 0x100000000;
    hi = (hi * 0x1b3 + carry + ((lo << 8) & 0xffffffff)) & 0xffffffff;
    lo = newLo;
  }
  return [
    for (var i = 3; i >= 0; i--) (hi >> (i * 8)) & 0xff,
    for (var i = 3; i >= 0; i--) (lo >> (i * 8)) & 0xff,
  ];
}

/// The one method channel and one event channel every transport shares.
class NativeChannel {
  NativeChannel._();

  /// The process-wide instance.
  static final instance = NativeChannel._();

  static const _methods = MethodChannel('dev.manukumarsb.offline_link');
  static const _events = EventChannel('dev.manukumarsb.offline_link/events');

  /// Every event from the native side, as a map with an `event` key.
  late final Stream<Map<Object?, Object?>> events = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<Object?, Object?>);

  /// Calls [method] for [transport] with [args].
  Future<T?> call<T>(
    String method,
    Transport transport, [
    Map<String, Object?> args = const {},
  ]) =>
      _methods.invokeMethod<T>(method, {'transport': transport.name, ...args});

  /// Parses a support/permission result.
  Future<TransportSupport> support(String method, Transport transport) async {
    final map = await call<Map<Object?, Object?>>(method, transport);
    return map == null
        ? const TransportSupport(TransportStatus.unsupported, 'No answer')
        : TransportSupport.fromMap(map);
  }
}
