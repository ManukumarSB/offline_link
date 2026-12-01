import Flutter
import Foundation

/// Sends an event map to Dart. Safe to call from any queue.
typealias Emit = ([String: Any?]) -> Void

/// What the plugin needs from each transport. Mirrors LinkTransport in Dart.
protocol LinkTransport: AnyObject {
  var name: String { get }
  func support() -> [String: Any?]
  func requestPermission(_ result: @escaping FlutterResult)
  func advertise(_ args: [String: Any], _ result: @escaping FlutterResult)
  func stopAdvertising()
  func startDiscovery(_ args: [String: Any], _ result: @escaping FlutterResult)
  func stopDiscovery()
  func connect(_ endpoint: String, _ result: @escaping FlutterResult)
  func resolve(_ endpoint: String, _ result: @escaping FlutterResult)
  func dispose()
}

extension LinkTransport {
  // iOS asks for local network and Bluetooth access itself, the first time
  // the app uses them, so most transports just report where they stand.
  func requestPermission(_ result: @escaping FlutterResult) {
    result(support())
  }

  func connect(_ endpoint: String, _ result: @escaping FlutterResult) {
    result(FlutterError(code: "unsupported", message: "\(name) has no native connect", details: nil))
  }

  func resolve(_ endpoint: String, _ result: @escaping FlutterResult) {
    result(FlutterError(code: "unsupported", message: "\(name) has nothing to resolve", details: nil))
  }
}

func status(_ name: String, _ reason: String? = nil) -> [String: Any?] {
  ["status": name, "reason": reason]
}

/// Placeholder until the Network-framework transport lands, so support()
/// gives an honest answer instead of a missing-plugin error.
// TODO: WiFiAware + DeviceDiscoveryUI pairing, behind canImport(WiFiAware).
final class AwareTransport: LinkTransport {
  let name = "aware"

  func support() -> [String: Any?] {
    if #available(iOS 26, *) {
      return status("unsupported", "Wi-Fi Aware on iPhone isn't implemented yet")
    }
    return status("unsupported", "Needs iOS 26 or newer")
  }

  func advertise(_ args: [String: Any], _ result: @escaping FlutterResult) { notYet(result) }
  func stopAdvertising() {}
  func startDiscovery(_ args: [String: Any], _ result: @escaping FlutterResult) { notYet(result) }
  func stopDiscovery() {}
  func dispose() {}

  private func notYet(_ result: FlutterResult) {
    result(FlutterError(code: "unsupported", message: support()["reason"] as? String, details: nil))
  }
}

/// Placeholder until the CoreBluetooth transport lands.
// TODO: CBPeripheralManager + CBCentralManager with the same UUIDs as Android.
final class BleTransport: LinkTransport {
  let name = "ble"

  func support() -> [String: Any?] {
    status("unsupported", "Bluetooth LE isn't implemented yet")
  }

  func advertise(_ args: [String: Any], _ result: @escaping FlutterResult) { notYet(result) }
  func stopAdvertising() {}
  func startDiscovery(_ args: [String: Any], _ result: @escaping FlutterResult) { notYet(result) }
  func stopDiscovery() {}
  func dispose() {}

  private func notYet(_ result: FlutterResult) {
    result(FlutterError(code: "unsupported", message: "Bluetooth LE isn't implemented yet", details: nil))
  }
}
