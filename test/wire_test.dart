import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_link/src/link_transport.dart';
import 'package:offline_link/src/wire.dart';

void main() {
  group('advertisedInfo / parseInfo', () {
    test('round-trips id and name', () {
      const me = LocalInfo(id: '0a1b2c3d', name: 'Manu’s Pixel', service: 'x');
      final s = parseInfo('ep', advertisedInfo(me))!;
      expect(s.id, '0a1b2c3d');
      expect(s.name, 'Manu’s Pixel');
      expect(s.endpoint, 'ep');
      expect(s.lost, isFalse);
    });

    test('accepts a bare id, as BLE adverts carry', () {
      final s = parseInfo('ep', 'deadbeef')!;
      expect(s.id, 'deadbeef');
      expect(s.name, isNull);
    });

    test('ignores strangers', () {
      expect(parseInfo('ep', 'Living Room TV'), isNull);
      expect(parseInfo('ep', null), isNull);
    });

    test('keeps the instance name within Bonjour\'s 63 bytes', () {
      final me = LocalInfo(id: '00000000', name: 'ñ' * 60, service: 'x');
      final info = advertisedInfo(me);
      expect(utf8.encode(info).length, lessThanOrEqualTo(63));
      expect(parseInfo('ep', info)!.name, 'ñ' * 26);
    });

    test('strips brackets so names can\'t spoof an id', () {
      const me = LocalInfo(id: '11111111', name: 'a [22222222]', service: 'x');
      expect(parseInfo('ep', advertisedInfo(me))!.id, '11111111');
    });
  });

  group('bleServiceUuid', () {
    test('matches the reference FNV-1a derivation', () {
      expect(bleServiceUuid('chat'), 'c4451a0d-9c2c-421c-9b64-c4c3a160359f');
    });

    test('differs per service and is a v4-shaped UUID', () {
      final a = bleServiceUuid('parkassist');
      expect(a, isNot(bleServiceUuid('parkassis')));
      expect(
        a,
        matches(
          RegExp(
            r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-'
            r'[0-9a-f]{12}$',
          ),
        ),
      );
    });
  });
}
