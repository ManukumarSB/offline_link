import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'connection.dart';
import 'lan_transport.dart';
import 'link_transport.dart';
import 'native_transport.dart';
import 'transport.dart';

/// Finds nearby phones running the same [serviceName] and connects to them,
/// over whichever [Transport]s this device supports.
///
/// ```dart
/// final link = OfflineLink(serviceName: 'parkassist', deviceName: 'Manu');
/// await link.requestPermissions();
/// link.connections.listen(handleIncoming);
/// await link.advertise();
/// await link.startDiscovery();
/// link.peers.listen((peers) => print(peers));
/// final conn = await link.connect(peer);
/// await conn.sendText('hi');
/// ```
class OfflineLink {
  /// Creates a link for [serviceName].
  ///
  /// [serviceName] must be 1–15 characters of lowercase letters, digits or
  /// hyphens, starting with a letter. It becomes the Bonjour service type
  /// `_<serviceName>._tcp`, which iOS apps must list under `NSBonjourServices`
  /// in Info.plist. Pick something specific to your app.
  ///
  /// [transports] limits which transports are used and sets the order
  /// [connect] tries them in. [id] identifies this phone to others; pass a
  /// stored value to keep it stable across launches, otherwise a random one
  /// is made.
  factory OfflineLink({
    required String serviceName,
    required String deviceName,
    List<Transport> transports = Transport.values,
    String? id,
  }) {
    _checkServiceName(serviceName);
    return OfflineLink._(
      LocalInfo(id: id ?? _randomId(), name: deviceName, service: serviceName),
      [
        for (final t in transports)
          t == Transport.lan ? LanTransport() : NativeTransport(t),
      ],
    );
  }

  /// Creates a link over the given transport implementations. Tests use this
  /// with in-memory fakes.
  @visibleForTesting
  factory OfflineLink.withTransports({
    required String serviceName,
    required String deviceName,
    required String id,
    required List<LinkTransport> transports,
  }) {
    _checkServiceName(serviceName);
    return OfflineLink._(
      LocalInfo(id: id, name: deviceName, service: serviceName),
      transports,
    );
  }

  OfflineLink._(this._me, List<LinkTransport> transports)
    : _transports = {for (final t in transports) t.kind: t} {
    for (final t in transports) {
      _subs
        ..add(t.sightings.listen((s) => _onSighting(t.kind, s)))
        ..add(t.incoming.listen((ch) => _onIncoming(t.kind, ch)));
    }
  }

  final LocalInfo _me;
  final Map<Transport, LinkTransport> _transports;
  final List<StreamSubscription<Object?>> _subs = [];
  final Map<String, _PeerState> _peers = {};
  final _peersController = StreamController<List<Peer>>.broadcast();
  final _connectionsController = StreamController<PeerConnection>.broadcast();
  bool _disposed = false;

  /// This phone's id, as other phones see it. Store it if you want it stable.
  String get id => _me.id;

  /// The service name both phones must share.
  String get serviceName => _me.service;

  /// The transports this link uses, in connect-preference order.
  List<Transport> get transports => _transports.keys.toList(growable: false);

  /// Nearby peers, re-emitted whenever one appears, disappears or becomes
  /// reachable over another transport. Starts emitting after
  /// [startDiscovery].
  Stream<List<Peer>> get peers => _peersController.stream;

  /// The peers known right now.
  List<Peer> get currentPeers => [for (final p in _peers.values) p.snapshot];

  /// Connections other phones opened to us. Only fires while advertising.
  Stream<PeerConnection> get connections => _connectionsController.stream;

  /// Checks each transport without asking the user for anything.
  Future<Map<Transport, TransportSupport>> support() async => {
    for (final t in _transports.values) t.kind: await _safeSupport(t),
  };

  /// Asks for the permissions [transports] need (all of them by default) and
  /// returns the resulting support.
  Future<Map<Transport, TransportSupport>> requestPermissions([
    Iterable<Transport>? transports,
  ]) async {
    final result = <Transport, TransportSupport>{};
    for (final t in _selected(transports)) {
      try {
        result[t.kind] = await t.requestPermission();
      } on Object catch (e) {
        result[t.kind] = TransportSupport(
          TransportStatus.unsupported,
          e.toString(),
        );
      }
    }
    return result;
  }

  /// Makes this phone visible on every available transport (or just
  /// [transports]) and starts accepting [connections]. Returns the ones that
  /// actually started; unavailable transports are skipped, not errors.
  Future<Set<Transport>> advertise({Iterable<Transport>? transports}) =>
      _startEach(transports, (t) => t.advertise(_me));

  /// Stops advertising. Open connections stay open.
  Future<void> stopAdvertising() =>
      _each(_transports.values, (t) => t.stopAdvertising());

  /// Starts looking for peers on every available transport (or just
  /// [transports]). Returns the ones that actually started.
  Future<Set<Transport>> startDiscovery({Iterable<Transport>? transports}) =>
      _startEach(transports, (t) => t.startDiscovery(_me));

  /// Stops looking for peers and clears [currentPeers].
  Future<void> stopDiscovery() async {
    await _each(_transports.values, (t) => t.stopDiscovery());
    _peers.clear();
    _emitPeers();
  }

  /// Connects to [peer].
  ///
  /// With [via], only that transport is tried. Otherwise each transport the
  /// peer is reachable on is tried in [transports] order until one works,
  /// so a failed Wi-Fi Aware link falls back to LAN, then BLE.
  Future<PeerConnection> connect(
    Peer peer, {
    Transport? via,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    _checkNotDisposed();
    final state = _peers[peer.id];
    if (state == null) {
      throw OfflineLinkException('${peer.name ?? peer.id} is out of range');
    }
    final order = [
      for (final t in _transports.keys)
        if ((via == null || via == t) && state.endpoints.containsKey(t)) t,
    ];
    if (order.isEmpty) {
      throw OfflineLinkException(
        '${peer.name ?? peer.id} is not reachable over '
        '${via?.name ?? 'any enabled transport'}',
        transport: via,
      );
    }

    final failures = <Transport, Object>{};
    for (final t in order) {
      try {
        final channel = await _transports[t]!
            .connect(state.endpoints[t]!)
            .timeout(timeout);
        return await openConnection(channel, t, _me, timeout: timeout);
      } on Object catch (e) {
        failures[t] = e;
      }
    }
    if (failures.length == 1) {
      final entry = failures.entries.single;
      throw OfflineLinkException(
        'Could not connect to ${peer.name ?? peer.id}',
        transport: entry.key,
        cause: entry.value,
      );
    }
    throw OfflineLinkException(
      'Could not connect to ${peer.name ?? peer.id} over any transport',
      cause: failures.entries
          .map((e) => '${e.key.name}: ${e.value}')
          .join('; '),
    );
  }

  /// Stops everything and closes the streams. The link can't be used after.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    await _each(_transports.values, (t) => t.dispose());
    await _peersController.close();
    await _connectionsController.close();
  }

  void _onSighting(Transport kind, Sighting s) {
    // LAN discovery sees our own advertisement too.
    if (s.id == _me.id) return;
    if (s.lost) {
      final state = _peers[s.id];
      // A peer can reappear under a new endpoint (Android rotates its BLE
      // address) before the old one expires; only drop the one that's gone.
      if (state == null || state.endpoints[kind] != s.endpoint) return;
      state.endpoints.remove(kind);
      if (state.endpoints.isEmpty) _peers.remove(s.id);
    } else {
      final state = _peers.putIfAbsent(s.id, () => _PeerState(s.id));
      state.endpoints[kind] = s.endpoint;
      if (s.name != null) state.name = s.name;
    }
    _emitPeers();
  }

  Future<void> _onIncoming(Transport kind, ByteChannel channel) async {
    try {
      final conn = await openConnection(channel, kind, _me);
      if (_disposed) {
        await conn.close();
        return;
      }
      // An incoming hello is the first time we learn a BLE peer's name.
      final known = _peers[conn.peer.id];
      if (known != null && known.name == null && conn.peer.name != null) {
        known.name = conn.peer.name;
        _emitPeers();
      }
      _connectionsController.add(conn);
    } on Object catch (e) {
      // A stranger that fails the handshake isn't worth an error event.
      debugPrint('offline_link: dropped incoming ${kind.name} link: $e');
    }
  }

  void _emitPeers() {
    if (!_peersController.isClosed) _peersController.add(currentPeers);
  }

  Iterable<LinkTransport> _selected(Iterable<Transport>? only) => only == null
      ? _transports.values
      : _transports.values.where((t) => only.contains(t.kind));

  Future<Set<Transport>> _startEach(
    Iterable<Transport>? only,
    Future<void> Function(LinkTransport) start,
  ) async {
    _checkNotDisposed();
    final started = <Transport>{};
    for (final t in _selected(only)) {
      if (!(await _safeSupport(t)).isAvailable) continue;
      try {
        await start(t);
        started.add(t.kind);
      } on Object catch (e) {
        debugPrint('offline_link: ${t.kind.name} failed to start: $e');
      }
    }
    return started;
  }

  Future<void> _each(
    Iterable<LinkTransport> ts,
    Future<void> Function(LinkTransport) action,
  ) async {
    for (final t in ts) {
      try {
        await action(t);
      } on Object catch (e) {
        debugPrint('offline_link: ${t.kind.name}: $e');
      }
    }
  }

  Future<TransportSupport> _safeSupport(LinkTransport t) async {
    try {
      return await t.support();
    } on Object catch (e) {
      return TransportSupport(TransportStatus.unsupported, e.toString());
    }
  }

  void _checkNotDisposed() {
    if (_disposed) throw StateError('OfflineLink was disposed');
  }
}

class _PeerState {
  _PeerState(this.id);

  final String id;
  String? name;
  final Map<Transport, String> endpoints = {};

  Peer get snapshot =>
      Peer(id: id, name: name, transports: endpoints.keys.toSet());
}

final _serviceName = RegExp(r'^[a-z](?:[a-z0-9-]{0,13}[a-z0-9])?$');

void _checkServiceName(String name) {
  if (!_serviceName.hasMatch(name) || name.contains('--')) {
    throw ArgumentError.value(
      name,
      'serviceName',
      'Use 1-15 lowercase letters, digits or single hyphens, starting with a '
          'letter (it becomes the Bonjour type _$name._tcp)',
    );
  }
}

String _randomId() {
  final r = Random.secure();
  return List.generate(
    4,
    (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}
