import Flutter
import Foundation

/// Routes Dart calls to the right transport and owns the event stream.
public class OfflineLinkPlugin: NSObject, FlutterPlugin, FlutterStreamHandler {
  private var sink: FlutterEventSink?
  private lazy var transports: [String: LinkTransport] = {
    let emit: Emit = { [weak self] event in
      DispatchQueue.main.async { self?.sink?(event) }
    }
    let all: [LinkTransport] = [AwareTransport(), LanTransport(emit: emit), BleTransport(emit: emit)]
    return Dictionary(uniqueKeysWithValues: all.map { ($0.name, $0) })
  }()

  public static func register(with registrar: FlutterPluginRegistrar) {
    let instance = OfflineLinkPlugin()
    let methods = FlutterMethodChannel(
      name: "dev.manukumarsb.offline_link", binaryMessenger: registrar.messenger())
    registrar.addMethodCallDelegate(instance, channel: methods)
    let events = FlutterEventChannel(
      name: "dev.manukumarsb.offline_link/events", binaryMessenger: registrar.messenger())
    events.setStreamHandler(instance)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    guard let name = args["transport"] as? String, let transport = transports[name] else {
      result(FlutterError(code: "bad_transport", message: "Unknown transport", details: nil))
      return
    }
    switch call.method {
    case "support":
      transport.checkSupport(result)
    case "requestPermission":
      transport.requestPermission(result)
    case "advertise":
      transport.advertise(args, result)
    case "stopAdvertising":
      transport.stopAdvertising()
      result(nil)
    case "startDiscovery":
      transport.startDiscovery(args, result)
    case "stopDiscovery":
      transport.stopDiscovery()
      result(nil)
    case "connect":
      transport.connect(args["endpoint"] as? String ?? "", result)
    case "resolve":
      transport.resolve(args["endpoint"] as? String ?? "", result)
    case "send":
      guard let id = args["channel"] as? Int, let pipe = Pipes.get(id),
        let bytes = args["bytes"] as? FlutterStandardTypedData
      else {
        result(FlutterError(code: "closed", message: "Connection is closed", details: nil))
        return
      }
      pipe.write(bytes.data, result)
    case "close":
      if let id = args["channel"] as? Int {
        Pipes.remove(id)?.close()
      }
      result(nil)
    case "dispose":
      transport.dispose()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    sink = events
    return nil
  }

  public func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }

  public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    transports.values.forEach { $0.dispose() }
    Pipes.closeAll()
  }
}
