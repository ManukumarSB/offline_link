// ignore_for_file: deprecated_member_use
// Examples use Material until our Flutter floor reaches 3.47 (material_ui).
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:offline_link/offline_link.dart';

void main() => runApp(const DemoApp());

/// Chat with nearby phones and compare how fast each transport is.
class DemoApp extends StatelessWidget {
  /// Creates the demo app.
  const DemoApp({super.key});

  @override
  Widget build(BuildContext context) {
    const seed = Color(0xFF2B7FFF);
    return MaterialApp(
      title: 'offline_link',
      theme: ThemeData(colorSchemeSeed: seed),
      darkTheme: ThemeData(colorSchemeSeed: seed, brightness: Brightness.dark),
      home: const HomePage(),
    );
  }
}

/// Transport status, going online, and the list of nearby phones.
class HomePage extends StatefulWidget {
  /// Creates the home page.
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  // Keep this in sync with NSBonjourServices in ios/Runner/Info.plist.
  static const service = 'offline-link';

  final _name = 'Phone ${Random().nextInt(9000) + 1000}';
  late final OfflineLink _link = OfflineLink(
    serviceName: service,
    deviceName: _name,
  );
  Map<Transport, TransportSupport> _support = {};
  List<Peer> _peers = [];
  bool _online = false;
  final List<StreamSubscription<Object?>> _subs = [];

  @override
  void initState() {
    super.initState();
    _subs
      ..add(_link.peers.listen((p) => setState(() => _peers = p)))
      ..add(_link.connections.listen(_openChat));
    _refresh();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _link.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final support = await _link.support();
    if (mounted) setState(() => _support = support);
  }

  Future<void> _toggleOnline(bool on) async {
    if (on) {
      final support = await _link.requestPermissions();
      setState(() => _support = support);
      final advertising = await _link.advertise();
      final discovering = await _link.startDiscovery();
      if (advertising.isEmpty && discovering.isEmpty) {
        _toast('No transport is available on this phone.');
        return;
      }
    } else {
      await _link.stopAdvertising();
      await _link.stopDiscovery();
    }
    setState(() => _online = on);
  }

  Future<void> _connect(Peer peer, [Transport? via]) async {
    try {
      final conn = await _link.connect(peer, via: via);
      _openChat(conn);
    } on OfflineLinkException catch (e) {
      _toast(e.message);
    }
  }

  void _openChat(PeerConnection conn) {
    if (!mounted) return;
    Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => ChatPage(connection: conn)));
  }

  void _toast(String message) => ScaffoldMessenger.of(
    context,
  ).showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(title: const Text('offline_link')),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Text('You are', style: Theme.of(context).textTheme.labelMedium),
            Text(_name, style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 16),
            for (final t in Transport.values) _TransportCard(t, _support[t]),
            const SizedBox(height: 8),
            SwitchListTile(
              value: _online,
              onChanged: _toggleOnline,
              title: const Text('Visible and searching'),
              subtitle: const Text(
                'Advertise and discover on every available transport',
              ),
            ),
            const Divider(height: 32),
            Text('Nearby', style: Theme.of(context).textTheme.titleMedium),
            if (_peers.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Text(
                  _online
                      ? 'Looking for phones running this app…'
                      : 'Turn on "Visible and searching" on both phones.',
                  style: TextStyle(color: scheme.onSurfaceVariant),
                ),
              ),
            for (final p in _peers)
              ListTile(
                leading: const CircleAvatar(child: Icon(Icons.smartphone)),
                title: Text(p.name ?? 'Unknown phone'),
                subtitle: Wrap(
                  spacing: 6,
                  children: [for (final t in p.transports) _TransportChip(t)],
                ),
                onTap: () => _connect(p),
                trailing: PopupMenuButton<Transport>(
                  tooltip: 'Connect over…',
                  onSelected: (t) => _connect(p, t),
                  itemBuilder: (_) => [
                    for (final t in p.transports)
                      PopupMenuItem(
                        value: t,
                        child: Text('Connect over ${_label(t)}'),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TransportCard extends StatelessWidget {
  const _TransportCard(this.transport, this.support);

  final Transport transport;
  final TransportSupport? support;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (color, label) = switch (support?.status) {
      TransportStatus.available => (Colors.green, 'Available'),
      TransportStatus.needsPermission => (Colors.orange, 'Needs permission'),
      TransportStatus.disabled => (Colors.orange, 'Turned off'),
      TransportStatus.unsupported => (scheme.outline, 'Unsupported'),
      null => (scheme.outline, 'Checking…'),
    };
    return Card(
      child: ListTile(
        leading: Icon(_icon(transport)),
        title: Text(_label(transport)),
        subtitle: support?.reason == null ? null : Text(support!.reason!),
        trailing: Chip(
          label: Text(label),
          side: BorderSide(color: color),
          labelStyle: TextStyle(color: color),
        ),
      ),
    );
  }
}

class _TransportChip extends StatelessWidget {
  const _TransportChip(this.transport);

  final Transport transport;

  @override
  Widget build(BuildContext context) => Chip(
    visualDensity: VisualDensity.compact,
    avatar: Icon(_icon(transport), size: 16),
    label: Text(_label(transport)),
  );
}

String _label(Transport t) => switch (t) {
  Transport.aware => 'Wi-Fi Aware',
  Transport.lan => 'Local network',
  Transport.ble => 'Bluetooth LE',
};

IconData _icon(Transport t) => switch (t) {
  Transport.aware => Icons.wifi_tethering,
  Transport.lan => Icons.router,
  Transport.ble => Icons.bluetooth,
};

/// A chat over one connection, plus a 1 MB speed test.
class ChatPage extends StatefulWidget {
  /// Creates a chat page for [connection].
  const ChatPage({super.key, required this.connection});

  /// The link to the other phone.
  final PeerConnection connection;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

// The first byte of each message says what it is, so text, test blobs and
// their acknowledgements can share one connection.
const _text = 1;
const _blob = 2;
const _ack = 3;

class _ChatPageState extends State<ChatPage> {
  final _input = TextEditingController();
  final _lines = <(bool mine, String text)>[];
  late final StreamSubscription<Uint8List> _sub;
  Stopwatch? _speedTest;
  bool _closed = false;

  PeerConnection get _conn => widget.connection;

  @override
  void initState() {
    super.initState();
    _sub = _conn.messages.listen(
      _onMessage,
      onError: (Object e) => _say('Error: $e'),
    );
    _conn.done.then((_) {
      if (mounted) setState(() => _closed = true);
    });
  }

  @override
  void dispose() {
    _sub.cancel();
    _conn.close();
    _input.dispose();
    super.dispose();
  }

  void _onMessage(Uint8List m) {
    if (m.isEmpty) return;
    final body = Uint8List.sublistView(m, 1);
    switch (m[0]) {
      case _text:
        setState(() => _lines.add((false, utf8.decode(body))));
      case _blob:
        _conn.send([_ack, ...utf8.encode('${body.length}')]);
        _say('Received ${_kb(body.length)} test blob');
      case _ack:
        final watch = _speedTest;
        if (watch == null) return;
        final bytes = int.parse(utf8.decode(body));
        final seconds = watch.elapsedMicroseconds / 1e6;
        _speedTest = null;
        _say(
          'Sent ${_kb(bytes)} in ${seconds.toStringAsFixed(2)} s · '
          '${_kb((bytes / seconds).round())}/s over ${_label(_conn.transport)}',
        );
    }
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;
    _input.clear();
    await _conn.send([_text, ...utf8.encode(text)]);
    setState(() => _lines.add((true, text)));
  }

  Future<void> _sendBlob() async {
    final blob = Uint8List(1024 * 1024 + 1)..[0] = _blob;
    _speedTest = Stopwatch()..start();
    _say('Sending 1 MB…');
    await _conn.send(blob);
  }

  void _say(String text) {
    if (mounted) setState(() => _lines.add((false, '· $text')));
  }

  String _kb(int bytes) => bytes >= 1024 * 1024
      ? '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB'
      : '${(bytes / 1024).toStringAsFixed(0)} KB';

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Text(_conn.peer.name ?? 'Unknown phone'),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(24),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              _closed
                  ? 'Disconnected'
                  : 'Connected over ${_label(_conn.transport)}',
              style: TextStyle(color: _closed ? scheme.error : scheme.primary),
            ),
          ),
        ),
        actions: [
          IconButton(
            tooltip: 'Send 1 MB speed test',
            onPressed: _closed ? null : _sendBlob,
            icon: const Icon(Icons.speed),
          ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(16),
              itemCount: _lines.length,
              itemBuilder: (_, i) {
                final (mine, text) = _lines[i];
                return Align(
                  alignment: mine
                      ? AlignmentDirectional.centerEnd
                      : AlignmentDirectional.centerStart,
                  child: Container(
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: mine
                          ? scheme.primaryContainer
                          : scheme.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Text(text),
                  ),
                );
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 8),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      enabled: !_closed,
                      decoration: const InputDecoration(hintText: 'Message'),
                      onSubmitted: (_) => _send(),
                    ),
                  ),
                  IconButton(
                    onPressed: _closed ? null : _send,
                    icon: const Icon(Icons.send),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
