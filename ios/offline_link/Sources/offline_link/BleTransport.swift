import CoreBluetooth
import Flutter
import Foundation

/// Bluetooth LE, in both roles. The advertising phone runs a GATT service
/// with two characteristics: the scanning phone writes to RX (with response)
/// and the advertiser notifies on TX. Same layout and UUIDs as the Android
/// side, so iPhone and Android can talk.
///
/// Both managers run on the main queue, which keeps all state below on one
/// thread.
final class BleTransport: NSObject, LinkTransport {
  let name = "ble"

  private static let rxUUID = CBUUID(string: "4f4c0001-6f66-466c-896e-6b0000000001")
  private static let txUUID = CBUUID(string: "4f4c0002-6f66-466c-896e-6b0000000002")
  private static let lostAfter: TimeInterval = 15
  private static let connectTimeout: TimeInterval = 15

  private let emit: Emit
  private var central: CBCentralManager?
  private var peripheralManager: CBPeripheralManager?
  private var serviceUUID: CBUUID?
  private var localId = ""
  private var stateWaiters: [() -> Void] = []

  // Advertising side.
  private var addedService: CBUUID?
  private var tx: CBMutableCharacteristic?
  private var pendingAdvertise: FlutterResult?
  private var incoming: [UUID: BleLink] = [:]

  // Scanning side.
  private var pendingScan: FlutterResult?
  private var scanning = false
  private var seen: [UUID: Seen] = [:]
  private var sweepTimer: Timer?
  private var outgoing: [UUID: Outgoing] = [:]

  private struct Seen {
    let peripheral: CBPeripheral
    let id: String
    var at: Date
  }

  private final class Outgoing {
    let id: Int
    let peripheral: CBPeripheral
    let link: BleLink
    var result: FlutterResult?
    var rx: CBCharacteristic?

    init(id: Int, peripheral: CBPeripheral, link: BleLink, result: @escaping FlutterResult) {
      self.id = id
      self.peripheral = peripheral
      self.link = link
      self.result = result
    }
  }

  init(emit: @escaping Emit) {
    self.emit = emit
  }

  func support() -> [String: Any?] {
    if #available(iOS 13.1, *) {
      switch CBManager.authorization {
      case .notDetermined:
        return status("needsPermission", "Bluetooth permission hasn't been asked for yet")
      case .denied:
        return status("needsPermission", "Bluetooth is turned off for this app in Settings")
      case .restricted:
        return status("unsupported", "Bluetooth is restricted on this device")
      default:
        break
      }
    }
    switch central?.state {
    case .poweredOff?:
      return status("disabled", "Turn on Bluetooth")
    case .unsupported?:
      return status("unsupported", "This device has no Bluetooth LE")
    case .unauthorized?:
      return status("needsPermission", "Allow Bluetooth for this app in Settings")
    default:
      return status("available")
    }
  }

  func checkSupport(_ result: @escaping FlutterResult) {
    // Creating the manager prompts for permission, so only do it once the
    // user has already said yes; then wait for its first real state.
    if #available(iOS 13.1, *), CBManager.authorization != .allowedAlways {
      result(support())
      return
    }
    whenStateKnown { [weak self] in result(self?.support()) }
  }

  func requestPermission(_ result: @escaping FlutterResult) {
    whenStateKnown { [weak self] in result(self?.support()) }
  }

  func advertise(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let uuid = args["bleUuid"] as? String, let id = args["id"] as? String else {
      result(FlutterError(code: "bad_args", message: "advertise needs bleUuid and id", details: nil))
      return
    }
    serviceUUID = CBUUID(string: uuid)
    localId = id
    pendingAdvertise?(FlutterError(code: "cancelled", message: "Advertising restarted", details: nil))
    pendingAdvertise = result
    let manager = ensurePeripheralManager()
    if manager.state == .poweredOn {
      startAdvertising()
    }
  }

  func stopAdvertising() {
    peripheralManager?.stopAdvertising()
  }

  func startDiscovery(_ args: [String: Any], _ result: @escaping FlutterResult) {
    guard let uuid = args["bleUuid"] as? String else {
      result(FlutterError(code: "bad_args", message: "startDiscovery needs bleUuid", details: nil))
      return
    }
    stopDiscovery()
    serviceUUID = CBUUID(string: uuid)
    pendingScan = result
    let manager = ensureCentral()
    if manager.state == .poweredOn {
      startScan()
    }
  }

  func stopDiscovery() {
    central?.stopScan()
    scanning = false
    sweepTimer?.invalidate()
    sweepTimer = nil
    seen.removeAll()
  }

  func connect(_ endpoint: String, _ result: @escaping FlutterResult) {
    guard let key = UUID(uuidString: endpoint), let target = seen[key]?.peripheral,
      let central = central
    else {
      result(FlutterError(code: "not_found", message: "Peer is no longer visible over Bluetooth LE", details: nil))
      return
    }
    let id = Pipes.newId()
    var connection: Outgoing?
    let link = BleLink(
      id: id, transport: name, emit: emit, waitsForAck: true,
      send: { chunk in
        guard let c = connection, let rx = c.rx else { return false }
        c.peripheral.writeValue(chunk, for: rx, type: .withResponse)
        return true
      },
      disconnect: { [weak self] in
        if let c = connection { self?.central?.cancelPeripheralConnection(c.peripheral) }
      })
    let out = Outgoing(id: id, peripheral: target, link: link, result: result)
    connection = out
    outgoing[target.identifier] = out
    target.delegate = self
    central.connect(target, options: nil)
    DispatchQueue.main.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
      self?.failOutgoing(target.identifier, "Bluetooth LE connect timed out")
    }
  }

  func dispose() {
    stopAdvertising()
    stopDiscovery()
    outgoing.keys.forEach { failOutgoing($0, "Bluetooth LE was stopped") }
    incoming.values.forEach { $0.finish(nil) }
    incoming.removeAll()
    peripheralManager?.removeAllServices()
    addedService = nil
  }

  @discardableResult
  private func ensureCentral() -> CBCentralManager {
    if let c = central { return c }
    let c = CBCentralManager(
      delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    central = c
    return c
  }

  private func ensurePeripheralManager() -> CBPeripheralManager {
    if let p = peripheralManager { return p }
    let p = CBPeripheralManager(delegate: self, queue: .main, options: nil)
    peripheralManager = p
    return p
  }

  private func whenStateKnown(_ then: @escaping () -> Void) {
    let manager = ensureCentral()
    if manager.state != .unknown && manager.state != .resetting {
      then()
    } else {
      stateWaiters.append(then)
    }
  }

  private func startAdvertising() {
    guard let manager = peripheralManager, let uuid = serviceUUID else { return }
    if addedService != uuid {
      manager.removeAllServices()
      let rx = CBMutableCharacteristic(
        type: Self.rxUUID, properties: [.write], value: nil, permissions: [.writeable])
      let notify = CBMutableCharacteristic(
        type: Self.txUUID, properties: [.notify], value: nil, permissions: [.readable])
      let service = CBMutableService(type: uuid, primary: true)
      service.characteristics = [rx, notify]
      tx = notify
      // Advertising starts from didAdd, once the service actually exists.
      manager.add(service)
      return
    }
    // iOS can't advertise service data, so the id goes in the local name.
    manager.startAdvertising([
      CBAdvertisementDataServiceUUIDsKey: [uuid],
      CBAdvertisementDataLocalNameKey: localId,
    ])
  }

  private func startScan() {
    guard let manager = central, let uuid = serviceUUID, !scanning else { return }
    scanning = true
    // Duplicates on, so a peer that stays in range keeps refreshing its
    // last-seen time and doesn't get swept as lost.
    manager.scanForPeripherals(
      withServices: [uuid], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    sweepTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
      self?.sweep()
    }
    pendingScan?(nil)
    pendingScan = nil
  }

  // BLE never says a device left, so anything quiet for a while is gone.
  private func sweep() {
    let cutoff = Date().addingTimeInterval(-Self.lostAfter)
    for (key, entry) in seen where entry.at < cutoff {
      seen[key] = nil
      emit(["event": "lost", "transport": name, "endpoint": key.uuidString, "info": entry.id])
    }
  }

  private func failOutgoing(_ key: UUID, _ message: String) {
    guard let out = outgoing.removeValue(forKey: key) else { return }
    let wasOpen = Pipes.get(out.id) != nil
    out.result?(FlutterError(code: "connect_failed", message: message, details: nil))
    out.result = nil
    out.link.finish(wasOpen ? message : nil)
    central?.cancelPeripheralConnection(out.peripheral)
  }

  private func openIncoming(_ central: CBCentral) {
    guard incoming[central.identifier] == nil, let manager = peripheralManager, let tx = tx else { return }
    let id = Pipes.newId()
    let link = BleLink(
      id: id, transport: name, emit: emit, waitsForAck: false,
      send: { chunk in
        manager.updateValue(chunk, for: tx, onSubscribedCentrals: [central])
      },
      // A peripheral can't drop a central; the CLOSE chunk asks it to leave.
      disconnect: {})
    link.maxPayload = central.maximumUpdateValueLength
    incoming[central.identifier] = link
    Pipes.add(id, link)
    emit(["event": "incoming", "transport": name, "channel": id])
  }
}

extension BleTransport: CBCentralManagerDelegate {
  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    if central.state != .unknown && central.state != .resetting {
      let waiters = stateWaiters
      stateWaiters.removeAll()
      waiters.forEach { $0() }
    }
    switch central.state {
    case .poweredOn:
      if pendingScan != nil { startScan() }
    case .poweredOff, .unauthorized, .unsupported:
      let reason = support()["reason"] as? String ?? "Bluetooth is unavailable"
      pendingScan?(FlutterError(code: "unavailable", message: reason, details: nil))
      pendingScan = nil
      scanning = false
      outgoing.keys.forEach { failOutgoing($0, reason) }
    default:
      break
    }
  }

  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData: [String: Any], rssi RSSI: NSNumber
  ) {
    // Android peers put the id in service data; iPhones use the local name.
    let fromServiceData = serviceUUID.flatMap {
      (advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data])?[$0]
    }.flatMap { String(data: $0, encoding: .utf8) }
    guard let id = fromServiceData ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String
    else { return }
    let key = peripheral.identifier
    if var entry = seen[key], entry.id == id {
      entry.at = Date()
      seen[key] = entry
      return
    }
    seen[key] = Seen(peripheral: peripheral, id: id, at: Date())
    emit(["event": "found", "transport": name, "endpoint": key.uuidString, "info": id])
  }

  func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
    guard let uuid = serviceUUID else { return }
    peripheral.discoverServices([uuid])
  }

  func centralManager(
    _ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?
  ) {
    failOutgoing(peripheral.identifier, error?.localizedDescription ?? "Could not connect")
  }

  func centralManager(
    _ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?
  ) {
    guard let out = outgoing[peripheral.identifier] else { return }
    if out.result != nil {
      failOutgoing(peripheral.identifier, error?.localizedDescription ?? "Peer disconnected")
    } else {
      outgoing[peripheral.identifier] = nil
      out.link.finish(nil)
    }
  }
}

extension BleTransport: CBPeripheralDelegate {
  func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
    guard let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else {
      failOutgoing(peripheral.identifier, "Peer isn't running offline_link over Bluetooth LE")
      return
    }
    peripheral.discoverCharacteristics([Self.rxUUID, Self.txUUID], for: service)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?
  ) {
    let chars = service.characteristics ?? []
    guard let out = outgoing[peripheral.identifier],
      let rx = chars.first(where: { $0.uuid == Self.rxUUID }),
      let notify = chars.first(where: { $0.uuid == Self.txUUID })
    else {
      failOutgoing(peripheral.identifier, "Peer isn't running offline_link over Bluetooth LE")
      return
    }
    out.rx = rx
    peripheral.setNotifyValue(true, for: notify)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic,
    error: Error?
  ) {
    guard let out = outgoing[peripheral.identifier], out.result != nil else { return }
    guard error == nil, characteristic.isNotifying else {
      failOutgoing(peripheral.identifier, error?.localizedDescription ?? "Could not subscribe to the peer")
      return
    }
    // The without-response size is ATT_MTU - 3, which keeps with-response
    // writes in a single packet instead of a slower long write.
    out.link.maxPayload = peripheral.maximumWriteValueLength(for: .withoutResponse)
    Pipes.add(out.id, out.link)
    out.result?(out.id)
    out.result = nil
  }

  func peripheral(
    _ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    guard let value = characteristic.value else { return }
    outgoing[peripheral.identifier]?.link.receive(value)
  }

  func peripheral(
    _ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?
  ) {
    outgoing[peripheral.identifier]?.link.sent(ok: error == nil)
  }
}

extension BleTransport: CBPeripheralManagerDelegate {
  func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
    switch peripheral.state {
    case .poweredOn:
      if pendingAdvertise != nil { startAdvertising() }
    case .poweredOff, .unauthorized, .unsupported:
      pendingAdvertise?(
        FlutterError(code: "unavailable", message: "Bluetooth is unavailable", details: nil))
      pendingAdvertise = nil
      addedService = nil
      incoming.values.forEach { $0.finish(nil) }
      incoming.removeAll()
    default:
      break
    }
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
    if let error = error {
      pendingAdvertise?(
        FlutterError(code: "advertise_failed", message: error.localizedDescription, details: nil))
      pendingAdvertise = nil
      return
    }
    addedService = service.uuid
    startAdvertising()
  }

  func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
    if let error = error {
      pendingAdvertise?(
        FlutterError(code: "advertise_failed", message: error.localizedDescription, details: nil))
    } else {
      pendingAdvertise?(nil)
    }
    pendingAdvertise = nil
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, central: CBCentral,
    didSubscribeTo characteristic: CBCharacteristic
  ) {
    openIncoming(central)
  }

  func peripheralManager(
    _ peripheral: CBPeripheralManager, central: CBCentral,
    didUnsubscribeFrom characteristic: CBCharacteristic
  ) {
    incoming.removeValue(forKey: central.identifier)?.finish(nil)
  }

  func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
    for request in requests where request.characteristic.uuid == Self.rxUUID {
      if let value = request.value {
        incoming[request.central.identifier]?.receive(value)
      }
    }
    if let first = requests.first {
      peripheral.respond(to: first, withResult: .success)
    }
  }

  func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
    incoming.values.forEach { $0.pump() }
  }
}

/// Turns a byte stream into BLE-sized chunks and back. Each chunk starts with
/// one byte: data, or close so either side can hang up (as the advertiser,
/// an iPhone has no way to drop a connected central). Mirrors BleLink in the
/// Android code.
final class BleLink: Pipe {
  private static let data: UInt8 = 0
  private static let closeMarker: UInt8 = 1

  /// Bytes per chunk the link can carry, header included.
  var maxPayload = 20

  private let id: Int
  private let transport: String
  private let emit: Emit
  private let waitsForAck: Bool
  private let send: (Data) -> Bool
  private let disconnect: () -> Void
  private var queue: [(Data, FlutterResult?)] = []
  private var busy = false
  private var closed = false

  init(
    id: Int, transport: String, emit: @escaping Emit, waitsForAck: Bool,
    send: @escaping (Data) -> Bool, disconnect: @escaping () -> Void
  ) {
    self.id = id
    self.transport = transport
    self.emit = emit
    self.waitsForAck = waitsForAck
    self.send = send
    self.disconnect = disconnect
  }

  func write(_ bytes: Data, _ result: @escaping FlutterResult) {
    guard !closed else {
      result(FlutterError(code: "closed", message: "Connection is closed", details: nil))
      return
    }
    if bytes.isEmpty {
      result(nil)
      return
    }
    // ATT caps an attribute value at 512 bytes whatever the MTU.
    let size = max(min(maxPayload, 512) - 1, 1)
    var offset = bytes.startIndex
    while offset < bytes.endIndex {
      let end = min(bytes.endIndex, offset + size)
      var chunk = Data([Self.data])
      chunk.append(bytes[offset..<end])
      queue.append((chunk, end == bytes.endIndex ? result : nil))
      offset = end
    }
    pump()
  }

  /// The peer acknowledged the last chunk (central writes only).
  func sent(ok: Bool) {
    busy = false
    guard !queue.isEmpty else { return }
    let (_, result) = queue.removeFirst()
    guard ok else {
      result?(FlutterError(code: "write_failed", message: "Bluetooth LE write failed", details: nil))
      finish("Bluetooth LE write failed")
      return
    }
    result?(nil)
    pump()
  }

  /// Sends as much of the queue as the stack will take right now.
  func pump() {
    while !busy && !closed, let (chunk, result) = queue.first {
      // A false return means the transmit queue is full; the delegate calls
      // pump() again when there's room.
      guard send(chunk) else { return }
      if waitsForAck {
        busy = true
        return
      }
      queue.removeFirst()
      result?(nil)
    }
  }

  func receive(_ chunk: Data) {
    guard !closed, let kind = chunk.first else { return }
    switch kind {
    case Self.data:
      emit([
        "event": "data", "transport": transport, "channel": id,
        "bytes": FlutterStandardTypedData(bytes: chunk.dropFirst()),
      ])
    case Self.closeMarker:
      finish(nil)
    default:
      break
    }
  }

  func close() {
    guard !closed else { return }
    queue.removeAll()
    _ = send(Data([Self.closeMarker]))
    // Give the close chunk a moment to leave before dropping the link.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
      self?.finish(nil)
    }
  }

  func finish(_ error: String?) {
    guard !closed else { return }
    closed = true
    Pipes.remove(id)
    queue.forEach { $0.1?(FlutterError(code: "closed", message: "Connection closed", details: nil)) }
    queue.removeAll()
    disconnect()
    emit(["event": "closed", "transport": transport, "channel": id, "error": error])
  }
}
