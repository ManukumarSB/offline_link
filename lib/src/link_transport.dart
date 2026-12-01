import 'dart:async';

import 'transport.dart';

/// Who we are, as told to other phones.
class LocalInfo {
  /// Creates the local identity.
  const LocalInfo({
    required this.id,
    required this.name,
    required this.service,
  });

  /// Random per-install id, 8 lowercase hex characters.
  final String id;

  /// Display name shown on the other phone.
  final String name;

  /// The app-chosen service name; only phones using the same one see each
  /// other.
  final String service;
}

/// A peer seen (or lost) by one transport.
class Sighting {
  /// Creates a sighting.
  const Sighting({
    required this.endpoint,
    required this.id,
    this.name,
    this.lost = false,
  });

  /// Transport-specific handle used to connect, opaque to Dart.
  final String endpoint;

  /// The peer's [LocalInfo.id].
  final String id;

  /// The peer's display name, when the transport can carry it.
  final String? name;

  /// True when the peer went out of range.
  final bool lost;
}

/// A raw, ordered, reliable byte pipe to one peer. Framing happens on top.
class ByteChannel {
  /// Wraps a transport's stream and write/close functions.
  ByteChannel({required this.input, required this.write, required this.close});

  /// Bytes from the peer. Ends when the link closes.
  final Stream<List<int>> input;

  /// Sends bytes to the peer.
  final Future<void> Function(List<int> bytes) write;

  /// Closes the link from our side.
  final Future<void> Function() close;
}

/// What OfflineLink needs from each transport. The native-backed ones and the
/// in-memory fake used in tests implement it.
abstract class LinkTransport {
  /// Which transport this is.
  Transport get kind;

  /// Whether it can be used right now.
  Future<TransportSupport> support();

  /// Asks the user for whatever permission this transport needs.
  Future<TransportSupport> requestPermission();

  /// Makes this phone visible to others and starts accepting connections.
  Future<void> advertise(LocalInfo me);

  /// Stops being visible. Open connections stay open.
  Future<void> stopAdvertising();

  /// Starts looking for phones advertising the same service.
  Future<void> startDiscovery(LocalInfo me);

  /// Stops looking.
  Future<void> stopDiscovery();

  /// Peers coming into and going out of range.
  Stream<Sighting> get sightings;

  /// Connections other phones opened to us while advertising.
  Stream<ByteChannel> get incoming;

  /// Opens a byte pipe to the peer behind [endpoint].
  Future<ByteChannel> connect(String endpoint);

  /// Stops everything and releases native resources.
  Future<void> dispose();
}
