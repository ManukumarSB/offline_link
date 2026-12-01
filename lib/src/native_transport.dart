import 'dart:async';
import 'dart:typed_data';

import 'link_transport.dart';
import 'transport.dart';
import 'wire.dart';

/// Wi-Fi Aware and BLE: discovery and the byte pipe both live on the native
/// side, and bytes cross the event channel.
class NativeTransport implements LinkTransport {
  /// Creates the Dart half of a native transport.
  NativeTransport(this.kind, {NativeChannel? channel})
    : _native = channel ?? NativeChannel.instance {
    _sub = _native.events.listen(_onEvent);
  }

  @override
  final Transport kind;

  final NativeChannel _native;
  late final StreamSubscription<Map<Object?, Object?>> _sub;
  final _sightings = StreamController<Sighting>.broadcast();
  final _incoming = StreamController<ByteChannel>.broadcast();
  final Map<int, StreamController<List<int>>> _pipes = {};

  // Data can beat the connect() reply across the two platform channels, so
  // bytes for a pipe we haven't opened yet wait here.
  final Map<int, List<List<int>>> _early = {};

  @override
  Stream<Sighting> get sightings => _sightings.stream;

  @override
  Stream<ByteChannel> get incoming => _incoming.stream;

  @override
  Future<TransportSupport> support() => _native.support('support', kind);

  @override
  Future<TransportSupport> requestPermission() =>
      _native.support('requestPermission', kind);

  @override
  Future<void> advertise(LocalInfo me) =>
      _native.call<void>('advertise', kind, _args(me));

  @override
  Future<void> stopAdvertising() => _native.call<void>('stopAdvertising', kind);

  @override
  Future<void> startDiscovery(LocalInfo me) =>
      _native.call<void>('startDiscovery', kind, _args(me));

  @override
  Future<void> stopDiscovery() => _native.call<void>('stopDiscovery', kind);

  @override
  Future<ByteChannel> connect(String endpoint) async {
    final id = await _native.call<int>('connect', kind, {'endpoint': endpoint});
    if (id == null) throw StateError('Native connect returned no channel');
    return _open(id);
  }

  @override
  Future<void> dispose() async {
    await _sub.cancel();
    for (final pipe in _pipes.values) {
      await pipe.close();
    }
    _pipes.clear();
    await _native.call<void>('dispose', kind);
    await _sightings.close();
    await _incoming.close();
  }

  Map<String, Object?> _args(LocalInfo me) => {
    'service': me.service,
    'info': advertisedInfo(me),
    'id': me.id,
    'bleUuid': bleServiceUuid(me.service),
  };

  void _onEvent(Map<Object?, Object?> e) {
    if (e['transport'] != kind.name) return;
    switch (e['event']) {
      case 'found' || 'lost':
        final s = parseInfo(
          e['endpoint']! as String,
          e['info'] as String?,
          lost: e['event'] == 'lost',
        );
        if (s != null) _sightings.add(s);
      case 'incoming':
        _incoming.add(_open(e['channel']! as int));
      case 'data':
        final id = e['channel']! as int;
        final bytes = e['bytes']! as Uint8List;
        // ignore: close_sinks, owned by _pipes and closed on 'closed' or dispose
        final pipe = _pipes[id];
        if (pipe != null) {
          pipe.add(bytes);
        } else {
          (_early[id] ??= []).add(bytes);
        }
      case 'closed':
        final id = e['channel']! as int;
        final error = e['error'] as String?;
        final pipe = _pipes.remove(id);
        if (pipe == null) {
          // Closed before Dart picked it up; remember so _open ends it.
          (_early[id] ??= []).add(const <int>[]);
          return;
        }
        if (error != null) pipe.addError(StateError(error));
        pipe.close();
    }
  }

  ByteChannel _open(int id) {
    final pipe = StreamController<List<int>>();
    final early = _early.remove(id);
    var closedEarly = false;
    for (final bytes in early ?? const <List<int>>[]) {
      if (bytes.isEmpty) {
        closedEarly = true;
      } else {
        pipe.add(bytes);
      }
    }
    if (closedEarly) {
      pipe.close();
    } else {
      _pipes[id] = pipe;
    }
    return ByteChannel(
      input: pipe.stream,
      write: (bytes) => _native.call<void>('send', kind, {
        'channel': id,
        'bytes': bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
      }),
      close: () async {
        final open = _pipes.remove(id);
        await _native.call<void>('close', kind, {'channel': id});
        await open?.close();
      },
    );
  }
}
