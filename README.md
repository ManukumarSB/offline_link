# offline_link

Find nearby phones and send them messages with no internet, over Wi-Fi Aware,
the local network or Bluetooth LE, through one API.

I built it because every offline app I've worked on (field teams with no
signal, a parking lot with no router) ends up hand-rolling discovery and
sockets per platform, and the existing plugins can't link an iPhone to an
Android phone.

> **Status: in development, not on pub.dev yet.** The local network transport
> works and is tested on Android and iOS. Bluetooth LE works between Android
> devices (tested on two emulators); the iPhone side is written but untested.
> Wi-Fi Aware on Android is written but hasn't been tested on real hardware.
> Wi-Fi Aware on iPhone is next. See [what works today](#what-works-today).

## What works today

| Transport | Android | iOS | Notes |
|---|---|---|---|
| Local network (`Transport.lan`) | ✅ | ✅ | Same Wi-Fi or hotspot. iPhone ↔ Android works. Tested on emulator and simulator. |
| Wi-Fi Aware (`Transport.aware`) | 🧪 written, untested on hardware | ⏳ planned (iOS 26+) | Direct phone-to-phone Wi-Fi, no router. Android 10+ on supported phones. |
| Bluetooth LE (`Transport.ble`) | ✅ tested on two emulators | 🧪 written, untested on hardware | Slow (tens of KB/s on real radios) but works between almost any two phones, iPhone ↔ Android included. Foreground only. |

Transports that aren't available report it through `support()` with a reason,
so your UI can show the options honestly.

## Install

Not published yet. To try it, depend on the repo:

```yaml
dependencies:
  offline_link:
    git: https://github.com/ManukumarSB/offline_link
```

## Usage

```dart
import 'package:offline_link/offline_link.dart';

final link = OfflineLink(serviceName: 'parkassist', deviceName: 'Manu’s phone');

// Ask for whatever permissions the transports need.
await link.requestPermissions();

// Someone connected to us.
link.connections.listen((conn) {
  conn.messages.listen((bytes) => print('got ${bytes.length} bytes'));
});

// Be visible, and look for others. Both return the transports that started.
await link.advertise();
await link.startDiscovery();

// One Peer per phone, even when it's visible over several transports.
link.peers.listen((peers) async {
  if (peers.isEmpty) return;
  final conn = await link.connect(peers.first); // fastest transport first
  await conn.sendText('hello');
});
```

`connect()` tries the peer's transports in order (Wi-Fi Aware, then local
network, then Bluetooth LE) and falls back if one fails. Pass `via:` to pick
one yourself. Messages arrive whole: one `send` on one side is one event on
`messages` on the other.

The [example app](example/lib/main.dart) shows each transport's status, lists
nearby phones, and has a chat screen with a 1 MB speed test.

## Setup

### Service name

Both phones must use the same `serviceName`: 1–15 lowercase letters, digits or
hyphens, starting with a letter. It becomes the Bonjour type
`_<serviceName>._tcp`, so make it specific to your app.

### iOS

Add to `ios/Runner/Info.plist`, using your own service name:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Find and connect to nearby phones on the same Wi-Fi.</string>
<key>NSBonjourServices</key>
<array>
  <string>_parkassist._tcp</string>
</array>
<!-- Only if you use Transport.ble -->
<key>NSBluetoothAlwaysUsageDescription</key>
<string>Find and connect to nearby phones when there's no Wi-Fi.</string>
```

iOS shows the local network prompt the first time the app advertises or
browses. There's no API to check whether the user allowed it; if they didn't,
discovery just never finds anyone. The Bluetooth prompt appears when you call
`requestPermissions()`, and `support()` reports the answer.

### Android

The plugin's manifest declares the permissions it needs, so there's nothing to
add. `requestPermissions()` asks for the runtime ones:

| Transport | Runtime permission |
|---|---|
| Local network | none |
| Wi-Fi Aware | `NEARBY_WIFI_DEVICES` on Android 13+ (declared `neverForLocation`), `ACCESS_FINE_LOCATION` before that |
| Bluetooth LE | `BLUETOOTH_SCAN` / `ADVERTISE` / `CONNECT` on Android 12+, `ACCESS_FINE_LOCATION` before that |

`ACCESS_FINE_LOCATION` is declared with `android:maxSdkVersion="32"`. If your
app needs location on newer Android too, declare it in your own manifest with
`tools:remove="android:maxSdkVersion"`.

## Security

- **Wi-Fi Aware** links are encrypted by the Wi-Fi hardware with a passphrase.
  Right now the passphrase is derived from the service name, so it keeps out
  strangers' radios but not someone who knows your service name. A way to pass
  your own is on the list.
- **Local network** traffic is plain TCP in 0.1, and **Bluetooth LE** links
  are unpaired and unencrypted. Anyone nearby with the right tools can read
  them. Encrypt sensitive data yourself until built-in encryption lands.
- Every connection starts with a small hello frame. Peers that use a different
  service name, or don't speak the protocol, are dropped.
- The plugin collects nothing and talks to no server. The iOS privacy manifest
  declares no tracking and no data collection.
- It only uses the operating system's own APIs (Android `WifiAwareManager` and
  `NsdManager`, Android and Apple Bluetooth LE, Apple's Network framework
  and `dns_sd`). There's no Google Play
  Services dependency, so it also works on Android phones without Google.

## Limitations

- Not on pub.dev until Wi-Fi Aware and Bluetooth LE have been tested on real
  phones.
- Wi-Fi Aware needs Android 10+ and hardware support (most Pixels and recent
  Samsung flagships; check `support()`). Most phones can't keep a Wi-Fi Aware
  link and a hotspot up at the same time.
- On iOS, the local network transport resolves a peer by briefly connecting to
  it, so the other phone sees one extra connection that closes straight away.
  The plugin ignores it.
- Bluetooth LE only works while the app is in the foreground, and a peer
  is reported lost about 15 seconds after it stops being heard.
- Android, iOS only. No web or desktop.

## Contributing

Issues and PRs are welcome. Please run `flutter analyze` and `flutter test`
before opening a PR. `example/integration_test/lan_test.dart` runs the real
local network transport on one emulator or simulator, and
`example/integration_test/ble_pair_test.dart` runs Bluetooth LE across two
devices (two Android emulators work; see the comment at the top).

Wi-Fi Aware™ is a trademark of Wi-Fi Alliance. The Bluetooth® word mark is
owned by Bluetooth SIG, Inc. This project isn't affiliated with either.
