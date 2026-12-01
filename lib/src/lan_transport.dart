import 'dart:async';
import 'dart:io';

import 'link_transport.dart';
import 'transport.dart';
import 'wire.dart';

/// Same Wi-Fi network or hotspot. The native side only does Bonjour / NSD
/// (advertise, browse, resolve); the bytes go over ordinary Dart sockets.
class LanTransport implements LinkTransport {
  /// Creates the LAN transport.
  LanTransport({NativeChannel? channel})
    : _native = channel ?? NativeChannel.instance {
    _sub = _native.events.listen(_onEvent);
  }

  @override
  Transport get kind => Transport.lan;

  final NativeChannel _native;
  late final StreamSubscription<Map<Object?, Object?>> _sub;
  final _sightings = StreamController<Sighting>.broadcast();
  final _incoming = StreamController<ByteChannel>.broadcast();
  ServerSocket? _server;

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
  Future<void> advertise(LocalInfo me) async {
    await _closeServer();
    // anyIPv6 without v6Only accepts IPv4 peers too.
    final server = await ServerSocket.bind(InternetAddress.anyIPv6, 0);
    _server = server;
    server.listen((s) => _incoming.add(socketChannel(s)));
    await _native.call<void>('advertise', kind, {
      'service': me.service,
      'info': advertisedInfo(me),
      'port': server.port,
    });
  }

  @override
  Future<void> stopAdvertising() async {
    await _native.call<void>('stopAdvertising', kind);
    await _closeServer();
  }

  @override
  Future<void> startDiscovery(LocalInfo me) =>
      _native.call<void>('startDiscovery', kind, {'service': me.service});

  @override
  Future<void> stopDiscovery() => _native.call<void>('stopDiscovery', kind);

  @override
  Future<ByteChannel> connect(String endpoint) async {
    final where = await _native.call<Map<Object?, Object?>>('resolve', kind, {
      'endpoint': endpoint,
    });
    final host = where?['host'] as String?;
    final port = where?['port'] as int?;
    if (host == null || port == null) {
      throw StateError('Could not resolve $endpoint');
    }
    final socket = await Socket.connect(
      host,
      port,
      timeout: const Duration(seconds: 8),
    );
    return socketChannel(socket);
  }

  @override
  Future<void> dispose() async {
    await _sub.cancel();
    await _native.call<void>('dispose', kind);
    await _closeServer();
    await _sightings.close();
    await _incoming.close();
  }

  void _onEvent(Map<Object?, Object?> e) {
    if (e['transport'] != kind.name) return;
    final event = e['event'];
    if (event != 'found' && event != 'lost') return;
    final s = parseInfo(
      e['endpoint']! as String,
      e['info'] as String?,
      lost: event == 'lost',
    );
    if (s != null) _sightings.add(s);
  }

  Future<void> _closeServer() async {
    await _server?.close();
    _server = null;
  }
}

/// Wraps a connected [Socket] as a [ByteChannel].
ByteChannel socketChannel(Socket socket) {
  socket.setOption(SocketOption.tcpNoDelay, true);
  // IOSink throws if add() races a pending flush(), so writes queue up.
  var queue = Future<void>.value();
  return ByteChannel(
    input: socket,
    write: (bytes) => queue = queue.then((_) {
      socket.add(bytes);
      return socket.flush();
    }),
    close: () async {
      socket.destroy();
    },
  );
}
