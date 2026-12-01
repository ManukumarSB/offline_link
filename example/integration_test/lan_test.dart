import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:offline_link/offline_link.dart';

// Runs the real LAN transport (Bonjour/NSD + sockets) inside one app: link A
// advertises, link B finds it, resolves it and connects. Works on a simulator
// or emulator, so it doesn't need a second phone.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('reports a status and reason for every transport', (_) async {
    final link = OfflineLink(serviceName: 'offline-link', deviceName: 'X');
    addTearDown(link.dispose);
    final support = await link.support();
    expect(support.keys, Transport.values);
    for (final s in support.values) {
      if (!s.isAvailable) expect(s.reason, isNotEmpty);
    }
  });

  testWidgets('finds, connects and chats over the local network', (_) async {
    final a = OfflineLink(
      serviceName: 'offline-link',
      deviceName: 'Phone A',
      id: 'aaaaaaaa',
      transports: [Transport.lan],
    );
    final b = OfflineLink(
      serviceName: 'offline-link',
      deviceName: 'Phone B',
      id: 'bbbbbbbb',
      transports: [Transport.lan],
    );
    addTearDown(a.dispose);
    addTearDown(b.dispose);

    expect((await a.support())[Transport.lan]!.isAvailable, isTrue);
    final incoming = a.connections.first;
    expect(await a.advertise(), {Transport.lan});

    final found = b.peers
        .map((peers) => peers.where((p) => p.id == 'aaaaaaaa'))
        .firstWhere((matches) => matches.isNotEmpty)
        .then((matches) => matches.first);
    expect(await b.startDiscovery(), {Transport.lan});
    final peer = await found.timeout(const Duration(seconds: 20));
    expect(peer.name, 'Phone A');

    final conn = await b.connect(peer);
    final server = await incoming.timeout(const Duration(seconds: 10));
    expect(conn.transport, Transport.lan);
    expect(server.peer.name, 'Phone B');

    await conn.sendText('hello over bonjour');
    expect(utf8.decode(await server.messages.first), 'hello over bonjour');

    final big = List<int>.generate(512 * 1024, (i) => i % 256);
    final reply = conn.messages.first;
    await server.send(big);
    expect(await reply, big);

    await conn.close();
    await server.done.timeout(const Duration(seconds: 5));
  });
}
