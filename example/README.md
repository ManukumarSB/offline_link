# offline_link example

A small chat app for trying offline_link between two phones.

- The home screen shows each transport's status (available, needs permission,
  turned off, unsupported) and why.
- Turn on **Visible and searching** on both phones; nearby phones appear with
  the transports they're reachable on. Tap one to connect, or use the menu to
  pick a transport.
- The chat screen has a speed test button that sends 1 MB and shows the
  throughput, so you can compare transports.

Run it on two phones with `flutter run`. Both must use the same service name
(`offline-link` here, listed under `NSBonjourServices` in
`ios/Runner/Info.plist`).

## Tests

- `integration_test/lan_test.dart` runs the local network transport inside
  one app, so it works on a single emulator or simulator.
- `integration_test/ble_pair_test.dart` runs Bluetooth LE across two devices;
  see the comment at the top of the file.
