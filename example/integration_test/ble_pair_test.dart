import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:offline_link/offline_link.dart';

// Two-device Bluetooth LE test. Run it on two devices at once, one with
// --dart-define=ROLE=a (advertises) and one with ROLE=b (scans and connects).
// Android emulators on the same machine share a virtual Bluetooth radio, so
// two emulators work. Grant the Bluetooth permissions from the host (adb
// shell pm grant) while it waits; it polls support() for up to a minute.
const role = String.fromEnvironment('ROLE');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('two phones link over Bluetooth LE (role $role)', (_) async {
    expect(role, anyOf('a', 'b'), reason: 'pass --dart-define=ROLE=a or b');
    final link = OfflineLink(
      serviceName: 'offline-link',
      deviceName: 'BLE $role',
      id: role == 'a' ? 'aaaaaaaa' : 'bbbbbbbb',
      transports: [Transport.ble],
    );
    addTearDown(link.dispose);

    var support = const TransportSupport(TransportStatus.unsupported);
    for (var i = 0; i < 60 && !support.isAvailable; i++) {
      support = (await link.support())[Transport.ble]!;
      if (!support.isAvailable) {
        await Future<void>.delayed(const Duration(seconds: 1));
      }
    }
    expect(support.isAvailable, isTrue, reason: '$support');

    final blob = List<int>.generate(20000, (i) => i % 256);
    if (role == 'a') {
      final incoming = link.connections.first;
      expect(await link.advertise(), {Transport.ble});
      final conn = await incoming.timeout(const Duration(seconds: 120));
      expect(conn.peer.name, 'BLE b');
      final messages = StreamIterator(conn.messages);
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 30)),
        isTrue,
      );
      expect(utf8.decode(messages.current), 'ping');
      await conn.send(blob);
      // A paused listener holds back the close (backpressure), so let go.
      await messages.cancel();
      // b checks the blob, then hangs up; that must reach us as done.
      await conn.done.timeout(const Duration(seconds: 120));
    } else {
      expect(await link.startDiscovery(), {Transport.ble});
      final peer = await link.peers
          .expand((peers) => peers)
          .firstWhere((p) => p.id == 'aaaaaaaa')
          .timeout(const Duration(seconds: 120));
      final conn = await link.connect(
        peer,
        timeout: const Duration(seconds: 30),
      );
      expect(conn.peer.name, 'BLE a');
      final reply = conn.messages.first;
      await conn.sendText('ping');
      final watch = Stopwatch()..start();
      expect(await reply.timeout(const Duration(seconds: 120)), blob);
      // ignore: avoid_print
      print('BLE: 20 KB in ${watch.elapsedMilliseconds} ms');
      await conn.close();
    }
  });
}
