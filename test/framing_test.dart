import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:offline_link/src/framing.dart';

void main() {
  Stream<List<int>> chunked(List<int> bytes, int size) async* {
    for (var i = 0; i < bytes.length; i += size) {
      yield bytes.sublist(i, (i + size).clamp(0, bytes.length));
    }
  }

  final messages = [
    Uint8List.fromList([1, 2, 3]),
    Uint8List(0),
    Uint8List.fromList(List.generate(70000, (i) => i % 251)),
    Uint8List.fromList('héllo'.codeUnits),
  ];
  final wire = [for (final m in messages) ...encodeFrame(m)];

  test('round-trips messages in one chunk', () async {
    final out = await Stream<List<int>>.value(
      wire,
    ).transform(const FrameDecoder()).toList();
    expect(out, messages);
  });

  for (final size in [1, 3, 4, 5, 1000]) {
    test('round-trips messages split into $size-byte chunks', () async {
      final out = await chunked(
        wire,
        size,
      ).transform(const FrameDecoder()).toList();
      expect(out, messages);
    });
  }

  test('rejects a frame over the limit', () {
    final big = encodeFrame(List.filled(11, 0));
    expect(
      Stream<List<int>>.value(
        big,
      ).transform(const FrameDecoder(maxLength: 10)).toList(),
      throwsFormatException,
    );
  });

  test('fails when the stream ends mid-frame', () {
    final cut = encodeFrame([1, 2, 3, 4]).sublist(0, 6);
    expect(
      Stream<List<int>>.value(cut).transform(const FrameDecoder()).toList(),
      throwsFormatException,
    );
  });

  test('length prefix is 4 bytes big-endian', () {
    expect(encodeFrame(List.filled(258, 7)).sublist(0, 4), [0, 0, 1, 2]);
  });
}
