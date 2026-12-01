import 'dart:async';
import 'dart:typed_data';

/// Largest message we'll accept. A corrupt or hostile length header could
/// otherwise make us try to buffer gigabytes.
const maxFrameLength = 64 * 1024 * 1024;

/// Prefixes [payload] with its length as a 4-byte big-endian integer.
///
/// Every transport hands us a plain byte stream, so this is what turns it
/// back into the separate messages the app sent.
Uint8List encodeFrame(List<int> payload) {
  if (payload.length > maxFrameLength) {
    throw ArgumentError.value(
      payload.length,
      'payload',
      'Messages are limited to $maxFrameLength bytes',
    );
  }
  final out = Uint8List(4 + payload.length);
  ByteData.sublistView(out).setUint32(0, payload.length);
  out.setRange(4, out.length, payload);
  return out;
}

/// Splits a byte stream back into the frames [encodeFrame] produced, however
/// the bytes were chunked on the way.
class FrameDecoder extends StreamTransformerBase<List<int>, Uint8List> {
  /// Creates a decoder that rejects frames longer than [maxLength].
  const FrameDecoder({this.maxLength = maxFrameLength});

  /// Frames above this size fail the stream with a [FormatException].
  final int maxLength;

  @override
  Stream<Uint8List> bind(Stream<List<int>> stream) =>
      // Not async*: cancelling an async* stream waits for its `await for`
      // to get another chunk, which on an idle link never comes.
      Stream<Uint8List>.eventTransformed(
        stream,
        (sink) => _FrameSink(sink, maxLength),
      );
}

class _FrameSink implements EventSink<List<int>> {
  _FrameSink(this._out, this._maxLength);

  final EventSink<Uint8List> _out;
  final int _maxLength;
  Uint8List _pending = Uint8List(0);
  bool _failed = false;

  @override
  void add(List<int> chunk) {
    if (_failed) return;
    if (_pending.isEmpty) {
      _pending = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
    } else {
      _pending =
          (BytesBuilder(copy: false)
                ..add(_pending)
                ..add(chunk))
              .takeBytes();
    }

    var offset = 0;
    while (_pending.length - offset >= 4) {
      final length = ByteData.sublistView(
        _pending,
        offset,
        offset + 4,
      ).getUint32(0);
      if (length > _maxLength) {
        _failed = true;
        _out
          ..addError(
            FormatException(
              'Frame of $length bytes is over the $_maxLength byte limit',
            ),
          )
          ..close();
        return;
      }
      if (_pending.length - offset - 4 < length) break;
      // Copy, so the app can keep a message without pinning the whole
      // receive buffer in memory.
      _out.add(
        Uint8List.fromList(
          Uint8List.sublistView(_pending, offset + 4, offset + 4 + length),
        ),
      );
      offset += 4 + length;
    }
    if (offset > 0) _pending = Uint8List.sublistView(_pending, offset);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _out.addError(error, stackTrace);

  @override
  void close() {
    if (_failed) return;
    if (_pending.isNotEmpty) {
      _out.addError(
        const FormatException('Connection closed in the middle of a frame'),
      );
    }
    _out.close();
  }
}
