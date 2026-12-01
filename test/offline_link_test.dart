import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_link/offline_link.dart';
import 'package:offline_link/src/connection.dart';
import 'package:offline_link/src/framing.dart';
import 'package:offline_link/src/link_transport.dart';

import 'fake_transport.dart';

void main() {
  late Air air;

  OfflineLink phone(
    String id,
    String name, {
    List<FakeTransport>? transports,
    String service = 'chat',
  }) => OfflineLink.withTransports(
    serviceName: service,
    deviceName: name,
    id: id,
    transports:
        transports ??
        [
          FakeTransport(Transport.aware, air),
          FakeTransport(Transport.lan, air),
          FakeTransport(Transport.ble, air),
        ],
  );

  setUp(() => air = Air());

  test('two phones find each other as one peer per device', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final b = phone('bbbbbbbb', 'Bob');
    await a.advertise();
    await b.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    expect(b.currentPeers, hasLength(1));
    final peer = b.currentPeers.single;
    expect(peer.id, 'aaaaaaaa');
    expect(peer.name, 'Alice');
    expect(peer.transports, Transport.values.toSet());
  });

  test('does not list itself', () async {
    final a = phone('aaaaaaaa', 'Alice');
    await a.advertise();
    await a.startDiscovery();
    await pumpEventQueue();
    expect(a.currentPeers, isEmpty);
  });

  test('ignores phones using another service', () async {
    final a = phone('aaaaaaaa', 'Alice', service: 'other');
    final b = phone('bbbbbbbb', 'Bob');
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();
    expect(b.currentPeers, isEmpty);
  });

  test('a peer is dropped only when its last transport is lost', () async {
    final aAware = FakeTransport(Transport.aware, air);
    final aLan = FakeTransport(Transport.lan, air);
    final a = phone('aaaaaaaa', 'Alice', transports: [aAware, aLan]);
    final b = phone('bbbbbbbb', 'Bob');
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    await aAware.stopAdvertising();
    await pumpEventQueue();
    expect(b.currentPeers.single.transports, {Transport.lan});

    await aLan.stopAdvertising();
    await pumpEventQueue();
    expect(b.currentPeers, isEmpty);
  });

  test('a stale endpoint expiring does not drop the peer', () async {
    final ble = FakeTransport(Transport.ble, air);
    final b = phone('bbbbbbbb', 'Bob', transports: [ble]);
    ble
      ..inject(const Sighting(endpoint: 'old', id: 'aaaaaaaa'))
      ..inject(const Sighting(endpoint: 'new', id: 'aaaaaaaa'))
      ..inject(const Sighting(endpoint: 'old', id: 'aaaaaaaa', lost: true));
    await pumpEventQueue();
    expect(b.currentPeers.single.transports, {Transport.ble});

    ble.inject(const Sighting(endpoint: 'new', id: 'aaaaaaaa', lost: true));
    await pumpEventQueue();
    expect(b.currentPeers, isEmpty);
  });

  test(
    'connects over the preferred transport and exchanges messages',
    () async {
      final a = phone('aaaaaaaa', 'Alice');
      final b = phone('bbbbbbbb', 'Bob');
      final incoming = a.connections.first;
      await a.advertise();
      await b.startDiscovery();
      await pumpEventQueue();

      final conn = await b.connect(b.currentPeers.single);
      final server = await incoming;
      expect(conn.transport, Transport.aware);
      expect(conn.peer.name, 'Alice');
      expect(server.peer.id, 'bbbbbbbb');
      expect(server.peer.name, 'Bob');

      await conn.sendText('hello');
      await conn.send([1, 2, 3]);
      final got = await server.messages.take(2).toList();
      expect(utf8.decode(got[0]), 'hello');
      expect(got[1], [1, 2, 3]);

      await server.sendText('hi back');
      expect(utf8.decode(await conn.messages.first), 'hi back');
    },
  );

  test('falls back to the next transport when one fails', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final b = phone(
      'bbbbbbbb',
      'Bob',
      transports: [
        FakeTransport(Transport.aware, air, failConnect: true),
        FakeTransport(Transport.lan, air),
      ],
    );
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    final conn = await b.connect(b.currentPeers.single);
    expect(conn.transport, Transport.lan);
  });

  test('via limits the attempt to one transport', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final b = phone('bbbbbbbb', 'Bob');
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    final conn = await b.connect(b.currentPeers.single, via: Transport.ble);
    expect(conn.transport, Transport.ble);
  });

  test('reports every failure when all transports fail', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final b = phone(
      'bbbbbbbb',
      'Bob',
      transports: [
        FakeTransport(Transport.aware, air, failConnect: true),
        FakeTransport(Transport.lan, air, failConnect: true),
      ],
    );
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    await expectLater(
      b.connect(b.currentPeers.single),
      throwsA(
        isA<OfflineLinkException>().having(
          (e) => e.cause.toString(),
          'cause',
          allOf(contains('aware'), contains('lan')),
        ),
      ),
    );
  });

  test('a BLE-only peer learns its name from the handshake', () async {
    final a = phone(
      'aaaaaaaa',
      'Alice',
      transports: [FakeTransport(Transport.ble, air)],
    );
    final b = phone(
      'bbbbbbbb',
      'Bob',
      transports: [FakeTransport(Transport.ble, air)],
    );
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();
    expect(b.currentPeers.single.name, isNull);

    final conn = await b.connect(b.currentPeers.single);
    expect(conn.peer.name, 'Alice');
  });

  test('skips unavailable transports and requests permissions', () async {
    final aware = FakeTransport(
      Transport.aware,
      air,
      status: TransportStatus.unsupported,
    );
    final ble = FakeTransport(
      Transport.ble,
      air,
      status: TransportStatus.needsPermission,
    );
    final a = phone('aaaaaaaa', 'Alice', transports: [aware, ble]);

    expect(await a.advertise(), isEmpty);
    final support = await a.requestPermissions([Transport.ble]);
    expect(support[Transport.ble]!.isAvailable, isTrue);
    expect(ble.permissionRequests, 1);
    expect(aware.permissionRequests, 0);
    expect(await a.advertise(), {Transport.ble});
  });

  test('done completes when the other side closes', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final b = phone('bbbbbbbb', 'Bob');
    final incoming = a.connections.first;
    await a.advertise();
    await b.startDiscovery();
    await pumpEventQueue();

    final conn = await b.connect(b.currentPeers.single);
    final server = await incoming;
    // Listening and then stopping must not stop us noticing the close.
    await server.sendText('bye');
    await conn.messages.first;
    await server.close();
    await conn.done.timeout(const Duration(seconds: 1));
    expect(conn.isClosed, isTrue);
    expect(() => conn.sendText('x'), throwsA(isA<OfflineLinkException>()));
  });

  test('handshakes over a Stream<Uint8List>, like a Socket', () async {
    final toUs = StreamController<Uint8List>();
    final fromUs = StreamController<List<int>>();
    const me = LocalInfo(id: 'aaaaaaaa', name: 'Alice', service: 'chat');
    final opening = openConnection(
      ByteChannel(
        input: toUs.stream,
        write: (b) async => fromUs.add(b),
        close: () async {},
      ),
      Transport.lan,
      me,
    );
    final hello = jsonEncode({
      'p': 'offline_link',
      'v': 1,
      'id': 'bbbbbbbb',
      'name': 'Bob',
      'service': 'chat',
    });
    toUs.add(encodeFrame(utf8.encode(hello)));
    expect((await opening).peer.name, 'Bob');
    unawaited(toUs.close());
    unawaited(fromUs.close());
  });

  test('done fires after a paused listener cancels', () async {
    final toUs = StreamController<List<int>>();
    const me = LocalInfo(id: 'aaaaaaaa', name: 'Alice', service: 'chat');
    final opening = openConnection(
      ByteChannel(input: toUs.stream, write: (_) async {}, close: () async {}),
      Transport.ble,
      me,
    );
    final hello = jsonEncode({
      'p': 'offline_link',
      'v': 1,
      'id': 'bbbbbbbb',
      'name': 'Bob',
      'service': 'chat',
    });
    toUs.add(encodeFrame(utf8.encode(hello)));
    final conn = await opening;

    // Cancelling while paused (as StreamIterator does between moveNext
    // calls) must not leave the link paused.
    final listener = conn.messages.listen(null)..pause();
    await pumpEventQueue();
    await listener.cancel();
    unawaited(toUs.close());
    await conn.done.timeout(const Duration(seconds: 1));
  });

  test('rejects service names Bonjour would refuse', () {
    for (final bad in [
      '',
      'Chat',
      '1chat',
      'chat-',
      'a--b',
      'way-too-long-name',
    ]) {
      expect(
        () => phone('aaaaaaaa', 'A', service: bad),
        throwsArgumentError,
        reason: bad,
      );
    }
    expect(
      phone('aaaaaaaa', 'A', service: 'park-assist').serviceName,
      'park-assist',
    );
  });

  test('dispose stops the streams', () async {
    final a = phone('aaaaaaaa', 'Alice');
    final done = Completer<void>();
    a.peers.listen(null, onDone: done.complete);
    await a.dispose();
    await done.future.timeout(const Duration(seconds: 1));
    expect(a.advertise, throwsStateError);
  });
}
