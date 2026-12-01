import Flutter
import Foundation

/// Sends an event map to Dart. Safe to call from any queue.
typealias Emit = ([String: Any?]) -> Void

/// What the plugin needs from each transport. Mirrors LinkTransport in Dart.
protocol LinkTransport: AnyObject {
  var name: String { get }
  func support() -> [String: Any?]
  /// Like support(), for transports that only learn their state from a callback.
  func checkSupport(_ result: @escaping FlutterResult)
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
  func checkSupport(_ result: @escaping FlutterResult) {
    result(support())
  }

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

/// One open byte pipe that native code bridges to Dart.
protocol Pipe: AnyObject {
  func write(_ bytes: Data, _ result: @escaping FlutterResult)
  func close()
}

/// Every open pipe, so send/close calls from Dart find theirs by id.
enum Pipes {
  private static var nextId = 1
  private static var open: [Int: Pipe] = [:]

  static func newId() -> Int {
    defer { nextId += 1 }
    return nextId
  }

  static func add(_ id: Int, _ pipe: Pipe) { open[id] = pipe }

  @discardableResult
  static func remove(_ id: Int) -> Pipe? { open.removeValue(forKey: id) }

  static func get(_ id: Int) -> Pipe? { open[id] }

  static func closeAll() {
    open.values.forEach { $0.close() }
    open.removeAll()
  }
}
