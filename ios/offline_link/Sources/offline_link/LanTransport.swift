import Flutter
import Foundation
import Network
import dnssd

/// Bonjour on the local network. Dart owns the sockets; this side only
/// advertises, browses and resolves.
final class LanTransport: LinkTransport {
  let name = "lan"

  private let emit: Emit
  private var registration: DNSServiceRef?
  private var browser: NWBrowser?
  private var found: [String: NWEndpoint] = [:]
  private var probes: [ObjectIdentifier: NWConnection] = [:]

  init(emit: @escaping Emit) {
    self.emit = emit
  }

  // iOS has no API to ask whether local network access was granted; the
  // prompt appears on first use and a refusal shows up as a browse that
  // never finds anyone.
  func support() -> [String: Any?] {
    status("available")
  }

  func advertise(_ args: [String: Any], _ result: @escaping FlutterResult) {
    stopAdvertising()
    guard let service = args["service"] as? String, let info = args["info"] as? String,
      let port = args["port"] as? Int
    else {
      result(FlutterError(code: "bad_args", message: "advertise needs service, info and port", details: nil))
      return
    }
    // dns_sd rather than NWListener: the port belongs to Dart's server socket,
    // and NWListener can only advertise a port it listens on itself.
    var ref: DNSServiceRef?
    let error = DNSServiceRegister(
      &ref, 0, 0, info, "_\(service)._tcp", nil, nil, UInt16(port).bigEndian, 0, nil, nil, nil)
    guard error == kDNSServiceErr_NoError, let ref = ref else {
      result(FlutterError(code: "advertise_failed", message: "Bonjour registration failed (\(error))", details: nil))
      return
    }
    DNSServiceSetDispatchQueue(ref, .main)
    registration = ref
    result(nil)
  }

  func stopAdvertising() {
    if let ref = registration {
      DNSServiceRefDeallocate(ref)
    }
    registration = nil
  }

  func startDiscovery(_ args: [String: Any], _ result: @escaping FlutterResult) {
    stopDiscovery()
    guard let service = args["service"] as? String else {
      result(FlutterError(code: "bad_args", message: "startDiscovery needs service", details: nil))
      return
    }
    let browser = NWBrowser(for: .bonjour(type: "_\(service)._tcp", domain: "local."), using: .tcp)
    var replied = false
    browser.stateUpdateHandler = { [weak self] state in
      switch state {
      // .waiting is where the browser sits while the local network prompt is
      // up; it moves on to finding peers once the user allows it.
      case .ready, .waiting:
        if !replied {
          replied = true
          result(nil)
        }
      case .failed(let error):
        if !replied {
          replied = true
          result(FlutterError(code: "discovery_failed", message: "\(error)", details: nil))
        }
        self?.browser = nil
      default:
        break
      }
    }
    browser.browseResultsChangedHandler = { [weak self] _, changes in
      for change in changes {
        switch change {
        case .added(let r):
          self?.add(r.endpoint)
        case .removed(let r):
          self?.remove(r.endpoint)
        case .changed(let old, let new, _):
          self?.remove(old.endpoint)
          self?.add(new.endpoint)
        default:
          break
        }
      }
    }
    self.browser = browser
    browser.start(queue: .main)
  }

  func stopDiscovery() {
    browser?.cancel()
    browser = nil
    found.removeAll()
  }

  /// Bonjour hands out endpoints, not addresses, so connect briefly with
  /// Network.framework and read the address it used. IPv4 is forced because
  /// Dart sockets can't take scoped link-local IPv6 addresses.
  func resolve(_ endpoint: String, _ result: @escaping FlutterResult) {
    guard let target = found[endpoint] else {
      result(FlutterError(code: "not_found", message: "\(endpoint) is no longer visible", details: nil))
      return
    }
    let params = NWParameters.tcp
    if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
      ip.version = .v4
    }
    let probe = NWConnection(to: target, using: params)
    let key = ObjectIdentifier(probe)
    var replied = false
    let finish: (Any?) -> Void = { [weak self] value in
      guard !replied else { return }
      replied = true
      result(value)
      probe.cancel()
      self?.probes[key] = nil
    }
    probe.stateUpdateHandler = { state in
      switch state {
      case .ready:
        if case .hostPort(let host, let port)? = probe.currentPath?.remoteEndpoint,
          let address = LanTransport.string(host)
        {
          finish(["host": address, "port": Int(port.rawValue)])
        } else {
          finish(FlutterError(code: "resolve_failed", message: "No IPv4 address for \(endpoint)", details: nil))
        }
      case .failed(let error), .waiting(let error):
        finish(FlutterError(code: "resolve_failed", message: "\(error)", details: nil))
      default:
        break
      }
    }
    probes[key] = probe
    probe.start(queue: .main)
    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
      finish(FlutterError(code: "timeout", message: "Resolving \(endpoint) timed out", details: nil))
    }
  }

  func dispose() {
    stopAdvertising()
    stopDiscovery()
    probes.values.forEach { $0.cancel() }
    probes.removeAll()
  }

  private func add(_ endpoint: NWEndpoint) {
    guard case .service(let instance, _, _, _) = endpoint else { return }
    found[instance] = endpoint
    emit(["event": "found", "transport": name, "endpoint": instance, "info": instance])
  }

  private func remove(_ endpoint: NWEndpoint) {
    guard case .service(let instance, _, _, _) = endpoint else { return }
    found[instance] = nil
    emit(["event": "lost", "transport": name, "endpoint": instance, "info": instance])
  }

  private static func string(_ host: NWEndpoint.Host) -> String? {
    switch host {
    case .ipv4(let address):
      return address.rawValue.map(String.init).joined(separator: ".")
    case .name(let name, _):
      return name
    default:
      return nil
    }
  }
}
