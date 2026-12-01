import 'dart:async';

import 'package:offline_link/offline_link.dart';
import 'package:offline_link/src/link_transport.dart';

/// Shared "radio space" that fake transports discover and connect through.
class Air {
  final List<FakeTransport> _all = [];

  Iterable<FakeTransport> _advertisers(Transport kind) =>
      _all.where((t) => t.kind == kind && t.advertised != null);

  void _changed(FakeTransport source) {
    for (final t in _all) {
      if (t.kind == source.kind && t.discovering) t._rescan();
    }
  }
}

/// In-memory [LinkTransport]. Endpoints are simply the advertiser's id.
class FakeTransport implements LinkTransport {
  FakeTransport(
    this.kind,
    this.air, {
    this.status = TransportStatus.available,
    this.failConnect = false,
  }) {
    air._all.add(this);
  }

  @override
  final Transport kind;
  final Air air;
  TransportStatus status;
  bool failConnect;

  LocalInfo? advertised;
  bool discovering = false;
  String? _service;
  int permissionRequests = 0;
  final Set<String> _seen = {};
  final _sightings = StreamController<Sighting>.broadcast();
  final _incoming = StreamController<ByteChannel>.broadcast();

  @override
  Stream<Sighting> get sightings => _sightings.stream;

  @override
  Stream<ByteChannel> get incoming => _incoming.stream;

  @override
  Future<TransportSupport> support() async => TransportSupport(status);

  @override
  Future<TransportSupport> requestPermission() async {
    permissionRequests++;
    if (status == TransportStatus.needsPermission) {
      status = TransportStatus.available;
    }
    return TransportSupport(status);
  }

  @override
  Future<void> advertise(LocalInfo me) async {
    advertised = me;
    air._changed(this);
  }

  @override
  Future<void> stopAdvertising() async {
    advertised = null;
    air._changed(this);
  }

  @override
  Future<void> startDiscovery(LocalInfo me) async {
    discovering = true;
    _service = me.service;
    _rescan();
  }

  @override
  Future<void> stopDiscovery() async {
    discovering = false;
    _seen.clear();
  }

  void _rescan() {
    final now = {
      for (final t in air._advertisers(kind))
        if (t.advertised!.service == _service) t.advertised!.id: t.advertised!,
    };
    for (final id in _seen.difference(now.keys.toSet())) {
      _sightings.add(Sighting(endpoint: id, id: id, lost: true));
    }
    for (final info in now.values) {
      if (_seen.contains(info.id)) continue;
      _sightings.add(
        Sighting(
          endpoint: info.id,
          id: info.id,
          // Mimic BLE, whose adverts don't carry a name.
          name: kind == Transport.ble ? null : info.name,
        ),
      );
    }
    _seen
      ..clear()
      ..addAll(now.keys);
  }

  /// Pushes a raw sighting, for cases discovery alone can't produce.
  void inject(Sighting s) => _sightings.add(s);

  @override
  Future<ByteChannel> connect(String endpoint) async {
    if (failConnect) throw StateError('${kind.name} connect failed');
    final target = air
        ._advertisers(kind)
        .firstWhere(
          (t) => t.advertised!.id == endpoint,
          orElse: () => throw StateError('nobody at $endpoint'),
        );
    final toTarget = StreamController<List<int>>();
    final toUs = StreamController<List<int>>();
    target._incoming.add(_end(toTarget, toUs));
    return _end(toUs, toTarget);
  }

  ByteChannel _end(
    StreamController<List<int>> input,
    StreamController<List<int>> output,
  ) => ByteChannel(
    input: input.stream,
    write: (bytes) async {
      if (!output.isClosed) output.add(List.of(bytes));
    },
    // Not awaited: close() only completes once someone has listened.
    close: () async {
      unawaited(output.close());
      unawaited(input.close());
    },
  );

  @override
  Future<void> dispose() async {
    advertised = null;
    discovering = false;
    await _sightings.close();
    await _incoming.close();
  }
}
