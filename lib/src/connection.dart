import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'framing.dart';
import 'link_transport.dart';
import 'transport.dart';

/// Thrown when discovery or a connection fails.
class OfflineLinkException implements Exception {
  /// Creates an exception with a message and, optionally, what caused it.
  const OfflineLinkException(this.message, {this.transport, this.cause});

  /// What went wrong, in plain words.
  final String message;

  /// The transport involved, if it was a single one.
  final Transport? transport;

  /// The underlying error, if any.
  final Object? cause;

  @override
  String toString() {
    final via = transport == null ? '' : ' [${transport!.name}]';
    final why = cause == null ? '' : ': $cause';
    return 'OfflineLinkException$via: $message$why';
  }
}

/// A nearby phone running the same service.
///
/// The same phone can be visible over several transports at once; it's still
/// one [Peer], and [transports] lists every way to reach it.
class Peer {
  /// Creates a peer snapshot.
  const Peer({required this.id, required this.transports, this.name});

  /// Stable id the other phone chose for itself.
  final String id;

  /// Display name the other phone advertised. Null when only seen over a
  /// transport that can't carry one (BLE) and not connected yet.
  final String? name;

  /// Every transport this peer is currently reachable on.
  final Set<Transport> transports;

  @override
  bool operator ==(Object other) =>
      other is Peer &&
      other.id == id &&
      other.name == name &&
      other.transports.length == transports.length &&
      other.transports.containsAll(transports);

  @override
  int get hashCode =>
      Object.hash(id, name, Object.hashAllUnordered(transports));

  @override
  String toString() =>
      'Peer($id, ${name ?? '?'}, ${transports.map((t) => t.name).join('/')})';
}

/// An open link to one peer. Send and receive whole messages; the framing is
/// handled for you.
class PeerConnection {
  PeerConnection._(
    this.peer,
    this.transport,
    this._channel,
    this._messages,
    Future<void> linkClosed,
  ) {
    // Track the link itself rather than the message stream: the stream's own
    // done future never fires if nobody listens to it.
    _done = linkClosed.whenComplete(() => _closed = true);
  }

  /// Who's on the other end.
  final Peer peer;

  /// The transport this connection actually uses.
  final Transport transport;

  final ByteChannel _channel;
  final StreamController<Uint8List> _messages;
  late final Future<void> _done;
  bool _closed = false;

  /// Messages from the peer, one event per [send] on their side. Can only be
  /// listened to once; messages that arrive before you listen are buffered.
  Stream<Uint8List> get messages => _messages.stream;

  /// Completes when the connection closes, from either side.
  ///
  /// Pausing [messages] pauses reading from the link, so while you hold a
  /// paused subscription the close waits behind it. Cancel the subscription
  /// (or never listen) and `done` still fires.
  Future<void> get done => _done;

  /// Whether [close] was called or the peer went away.
  bool get isClosed => _closed;

  /// Sends one message.
  Future<void> send(List<int> bytes) {
    if (_closed) {
      throw OfflineLinkException('Connection is closed', transport: transport);
    }
    return _channel.write(encodeFrame(bytes));
  }

  /// Sends [text] as UTF-8.
  Future<void> sendText(String text) => send(utf8.encode(text));

  /// Closes the connection. Safe to call more than once.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _channel.close();
    if (!_messages.isClosed) await _messages.close();
  }
}

const _protocol = 'offline_link';
const _version = 1;

/// Exchanges hello frames over a fresh [channel] and returns the connection.
///
/// Both sides send theirs straight away, so it doesn't matter who connected
/// to whom. The hello is also where we catch two different apps that happen
/// to share a service name.
Future<PeerConnection> openConnection(
  ByteChannel channel,
  Transport transport,
  LocalInfo me, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final hello = Completer<Peer>();
  final linkClosed = Completer<void>();
  final messages = StreamController<Uint8List>();
  late final StreamSubscription<Uint8List> sub;

  void fail(Object error) {
    if (!linkClosed.isCompleted) linkClosed.complete();
    if (!hello.isCompleted) hello.completeError(error);
    if (!messages.isClosed) {
      messages
        ..addError(error)
        ..close();
    }
  }

  // cast(): a Socket is a Stream<Uint8List>, which passes as
  // Stream<List<int>> statically but fails transform()'s runtime check.
  sub = channel.input
      .cast<List<int>>()
      .transform(const FrameDecoder())
      .listen(
        (frame) {
          if (hello.isCompleted) {
            messages.add(frame);
            return;
          }
          try {
            hello.complete(_parseHello(frame, me, transport));
          } on Object catch (e) {
            fail(e);
            unawaited(channel.close());
          }
        },
        onError: (Object e) => fail(
          OfflineLinkException('Link failed', transport: transport, cause: e),
        ),
        onDone: () {
          if (!linkClosed.isCompleted) linkClosed.complete();
          if (!hello.isCompleted) {
            hello.completeError(
              OfflineLinkException(
                'Peer closed the link before saying hello',
                transport: transport,
              ),
            );
          }
          if (!messages.isClosed) messages.close();
        },
      );
  // If the app stops listening (say, after messages.first) we keep reading,
  // so `done` still fires when the peer goes away. Frames that arrive after
  // that are dropped by the cancelled controller.
  messages
    ..onPause = sub.pause
    ..onResume = sub.resume
    // A listener that cancels while paused never resumes us; undo its
    // pauses or the link would stay paused and `done` would never fire.
    ..onCancel = () {
      while (sub.isPaused) {
        sub.resume();
      }
    };

  final mine = jsonEncode({
    'p': _protocol,
    'v': _version,
    'id': me.id,
    'name': me.name,
    'service': me.service,
  });

  try {
    await channel.write(encodeFrame(utf8.encode(mine)));
    final peer = await hello.future.timeout(
      timeout,
      onTimeout: () => throw OfflineLinkException(
        'No hello from peer within ${timeout.inSeconds}s',
        transport: transport,
      ),
    );
    return PeerConnection._(
      peer,
      transport,
      channel,
      messages,
      linkClosed.future,
    );
  } on Object {
    await sub.cancel();
    await channel.close();
    rethrow;
  }
}

Peer _parseHello(Uint8List frame, LocalInfo me, Transport transport) {
  final Object? decoded;
  try {
    decoded = jsonDecode(utf8.decode(frame));
  } on FormatException {
    throw OfflineLinkException(
      'Peer is not speaking offline_link',
      transport: transport,
    );
  }
  if (decoded is! Map<String, Object?> || decoded['p'] != _protocol) {
    throw OfflineLinkException(
      'Peer is not speaking offline_link',
      transport: transport,
    );
  }
  if (decoded['service'] != me.service) {
    throw OfflineLinkException(
      'Peer uses service "${decoded['service']}", we use "${me.service}"',
      transport: transport,
    );
  }
  final id = decoded['id'];
  if (id is! String || id.isEmpty) {
    throw OfflineLinkException('Peer sent no id', transport: transport);
  }
  return Peer(
    id: id,
    name: decoded['name'] as String?,
    transports: {transport},
  );
}
