package dev.manukumarsb.offline_link

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.os.SystemClock
import io.flutter.plugin.common.MethodChannel.Result
import java.util.UUID

/**
 * Bluetooth LE. The advertising phone runs a GATT server with two
 * characteristics: the scanning phone writes to RX (with response, so nothing
 * is lost) and the server notifies on TX. The link counts as open once the
 * scanner subscribes to TX. Same layout and UUIDs as the iOS side, so iPhone
 * and Android can talk.
 *
 * Every GATT callback hops to the main thread, which keeps the state below
 * single-threaded. BLE is slow enough that this costs nothing.
 */
// Permissions are checked by the plugin (support() / requestPermissions())
// before any of these calls can happen.
@SuppressLint("MissingPermission")
internal class BleTransport(private val context: Context, private val emit: Emit) : LinkTransport {
  override val name = "ble"

  private val main = Handler(Looper.getMainLooper())
  private val manager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager?
  private val adapter get() = manager?.adapter
  private var serviceUuid: UUID? = null

  private var server: BluetoothGattServer? = null
  private var tx: BluetoothGattCharacteristic? = null
  private var advertising: AdvertiseCallback? = null
  private var pendingService: (() -> Unit)? = null
  private val serverLinks = HashMap<String, BleLink>()
  private val serverMtu = HashMap<String, Int>()

  private var scanning: ScanCallback? = null
  private val seen = HashMap<String, Seen>()
  private val clients = HashMap<Int, Client>()

  private class Seen(val device: BluetoothDevice, val id: String, var at: Long)

  private class Client(val gatt: BluetoothGatt, val link: BleLink, var result: Result?, val timeout: Runnable) {
    var rx: BluetoothGattCharacteristic? = null
  }

  override fun permissions(): Array<String> = if (Build.VERSION.SDK_INT >= 31) {
    arrayOf(
      Manifest.permission.BLUETOOTH_SCAN,
      Manifest.permission.BLUETOOTH_ADVERTISE,
      Manifest.permission.BLUETOOTH_CONNECT,
    )
  } else {
    arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
  }

  override fun support(): Map<String, Any?> = when {
    !context.packageManager.hasSystemFeature(PackageManager.FEATURE_BLUETOOTH_LE) || adapter == null ->
      status("unsupported", "This phone has no Bluetooth LE")
    adapter?.isEnabled != true -> status("disabled", "Turn on Bluetooth")
    else -> status("available")
  }

  override fun advertise(args: Map<String, Any?>, result: Result) {
    val a = adapter ?: return result.error("unsupported", "No Bluetooth adapter", null)
    val advertiser = a.bluetoothLeAdvertiser
      ?: return result.error("unsupported", "This phone can't advertise over Bluetooth LE", null)
    val uuid = UUID.fromString(args["bleUuid"] as String)
    val id = args["id"] as String
    stopAdvertising()

    val start = {
      val settings = AdvertiseSettings.Builder()
        .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_LATENCY)
        .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
        .setConnectable(true)
        .build()
      // The 128-bit UUID fills most of the 31-byte advert, so the id rides in
      // the scan response as service data.
      val data = AdvertiseData.Builder().addServiceUuid(ParcelUuid(uuid)).setIncludeDeviceName(false).build()
      val response = AdvertiseData.Builder()
        .addServiceData(ParcelUuid(uuid), id.toByteArray())
        .setIncludeDeviceName(false)
        .build()
      val callback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) = Ui.success(result)

        override fun onStartFailure(errorCode: Int) {
          advertising = null
          Ui.error(result, "advertise_failed", "Bluetooth LE advertising failed ($errorCode)")
        }
      }
      advertising = callback
      advertiser.startAdvertising(settings, data, response, callback)
    }

    // The GATT server outlives stopAdvertising() so open links survive it;
    // only rebuild it when the service changes.
    if (server != null && serviceUuid == uuid) {
      start()
      return
    }
    closeServer()
    val srv = manager?.openGattServer(context, serverCallback)
      ?: return result.error("advertise_failed", "Could not open a GATT server", null)
    server = srv
    serviceUuid = uuid
    val rx = BluetoothGattCharacteristic(
      RX_UUID,
      BluetoothGattCharacteristic.PROPERTY_WRITE,
      BluetoothGattCharacteristic.PERMISSION_WRITE,
    )
    val notify = BluetoothGattCharacteristic(TX_UUID, BluetoothGattCharacteristic.PROPERTY_NOTIFY, 0).apply {
      addDescriptor(
        BluetoothGattDescriptor(
          CCCD_UUID,
          BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE,
        ),
      )
    }
    tx = notify
    val service = BluetoothGattService(uuid, BluetoothGattService.SERVICE_TYPE_PRIMARY).apply {
      addCharacteristic(rx)
      addCharacteristic(notify)
    }
    // addService is asynchronous; advertising before it lands would let a
    // fast scanner connect to an empty server.
    pendingService = start
    if (!srv.addService(service)) {
      pendingService = null
      result.error("advertise_failed", "Could not add the GATT service", null)
    }
  }

  override fun stopAdvertising() {
    advertising?.let { cb -> runCatching { adapter?.bluetoothLeAdvertiser?.stopAdvertising(cb) } }
    advertising = null
  }

  override fun startDiscovery(args: Map<String, Any?>, result: Result) {
    val scanner = adapter?.bluetoothLeScanner
      ?: return result.error("unsupported", "Bluetooth is off or missing", null)
    stopDiscovery()
    val uuid = UUID.fromString(args["bleUuid"] as String)
    serviceUuid = serviceUuid ?: uuid
    val callback = object : ScanCallback() {
      override fun onScanResult(callbackType: Int, r: ScanResult) = Ui.run { sighted(r, uuid) }

      override fun onBatchScanResults(results: MutableList<ScanResult>) = Ui.run { results.forEach { sighted(it, uuid) } }

      override fun onScanFailed(errorCode: Int) {
        // startScan has no success callback, so a failure here comes after
        // we already replied; all we can do is stop pretending.
        Ui.run { scanning = null }
      }
    }
    scanning = callback
    val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(uuid)).build()
    val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build()
    scanner.startScan(listOf(filter), settings, callback)
    main.postDelayed(sweep, SWEEP_MS)
    result.success(null)
  }

  override fun stopDiscovery() {
    scanning?.let { cb -> runCatching { adapter?.bluetoothLeScanner?.stopScan(cb) } }
    scanning = null
    main.removeCallbacks(sweep)
    seen.clear()
  }

  override fun connect(endpoint: String, result: Result) {
    val target = seen[endpoint]?.device
      ?: return result.error("not_found", "Peer is no longer visible over Bluetooth LE", null)
    val id = Pipes.newId()
    lateinit var client: Client
    val link = BleLink(id, name, emit, waitsForAck = true, send = { chunk -> writeRx(client, chunk) }) {
      client.gatt.disconnect()
    }
    val timeout = Runnable { failClient(id, "Bluetooth LE connect timed out") }
    val gatt = target.connectGatt(context, false, clientCallback(id), BluetoothDevice.TRANSPORT_LE)
      ?: return result.error("connect_failed", "Could not start a GATT connection", null)
    client = Client(gatt, link, result, timeout)
    clients[id] = client
    main.postDelayed(timeout, CONNECT_TIMEOUT_MS)
  }

  override fun dispose() {
    stopAdvertising()
    stopDiscovery()
    clients.keys.toList().forEach { failClient(it, "Bluetooth LE was stopped") }
    closeServer()
  }

  private fun closeServer() {
    serverLinks.values.toList().forEach { it.finish(null) }
    serverLinks.clear()
    serverMtu.clear()
    server?.close()
    server = null
    tx = null
    pendingService = null
  }

  private fun sighted(r: ScanResult, uuid: UUID) {
    val record = r.scanRecord ?: return
    // Android peers put the id in service data; iPhones can only use the
    // local name.
    val id = record.getServiceData(ParcelUuid(uuid))?.let { String(it) } ?: record.deviceName ?: return
    val address = r.device.address
    val previous = seen[address]
    if (previous != null && previous.id == id) {
      previous.at = SystemClock.elapsedRealtime()
      return
    }
    seen[address] = Seen(r.device, id, SystemClock.elapsedRealtime())
    emit(sighting("found", address, id))
  }

  // BLE never says a device left, so anything quiet for a while is gone.
  private val sweep: Runnable = object : Runnable {
    override fun run() {
      val cutoff = SystemClock.elapsedRealtime() - LOST_AFTER_MS
      seen.entries.filter { it.value.at < cutoff }.forEach {
        seen.remove(it.key)
        emit(sighting("lost", it.key, it.value.id))
      }
      if (scanning != null) main.postDelayed(this, SWEEP_MS)
    }
  }

  private fun clientCallback(id: Int) = object : BluetoothGattCallback() {
    override fun onConnectionStateChange(gatt: BluetoothGatt, status: Int, newState: Int) = Ui.run {
      val client = clients[id] ?: return@run
      when (newState) {
        // A bigger MTU means fewer, larger chunks; 517 is the most Android allows.
        BluetoothProfile.STATE_CONNECTED -> gatt.requestMtu(517)
        BluetoothProfile.STATE_DISCONNECTED -> {
          if (client.result != null) {
            failClient(id, "Bluetooth LE peer disconnected ($status)")
          } else {
            clients.remove(id)
            client.link.finish(null)
            gatt.close()
          }
        }
      }
    }

    override fun onMtuChanged(gatt: BluetoothGatt, mtu: Int, status: Int) = Ui.run {
      clients[id]?.link?.maxPayload = mtu - 3
      gatt.discoverServices()
    }

    override fun onServicesDiscovered(gatt: BluetoothGatt, status: Int) = Ui.run {
      val client = clients[id] ?: return@run
      val service = serviceUuid?.let { gatt.getService(it) }
      val rx = service?.getCharacteristic(RX_UUID)
      val notify = service?.getCharacteristic(TX_UUID)
      val cccd = notify?.getDescriptor(CCCD_UUID)
      if (rx == null || notify == null || cccd == null) {
        failClient(id, "Peer isn't running offline_link over Bluetooth LE")
        return@run
      }
      client.rx = rx
      gatt.setCharacteristicNotification(notify, true)
      val value = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
      val started = if (Build.VERSION.SDK_INT >= 33) {
        gatt.writeDescriptor(cccd, value) == BluetoothStatusCodes.SUCCESS
      } else {
        @Suppress("DEPRECATION")
        cccd.value = value
        @Suppress("DEPRECATION")
        gatt.writeDescriptor(cccd)
      }
      if (!started) failClient(id, "Could not subscribe to the peer")
    }

    override fun onDescriptorWrite(gatt: BluetoothGatt, descriptor: BluetoothGattDescriptor, status: Int) = Ui.run {
      val client = clients[id] ?: return@run
      if (status != BluetoothGatt.GATT_SUCCESS) {
        failClient(id, "Could not subscribe to the peer ($status)")
        return@run
      }
      main.removeCallbacks(client.timeout)
      Pipes.add(id, client.link)
      client.result?.success(id)
      client.result = null
    }

    override fun onCharacteristicWrite(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, status: Int) =
      Ui.run { clients[id]?.link?.sent(status == BluetoothGatt.GATT_SUCCESS) }

    override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray) =
      Ui.run { clients[id]?.link?.receive(value) }

    // Android 12 and older only call this overload.
    @Suppress("OVERRIDE_DEPRECATION")
    override fun onCharacteristicChanged(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic) {
      @Suppress("DEPRECATION")
      val value = characteristic.value ?: return
      Ui.run { clients[id]?.link?.receive(value) }
    }
  }

  private fun writeRx(client: Client, chunk: ByteArray): Boolean {
    val rx = client.rx ?: return false
    return if (Build.VERSION.SDK_INT >= 33) {
      client.gatt.writeCharacteristic(rx, chunk, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) ==
        BluetoothStatusCodes.SUCCESS
    } else {
      @Suppress("DEPRECATION")
      rx.value = chunk
      rx.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
      @Suppress("DEPRECATION")
      client.gatt.writeCharacteristic(rx)
    }
  }

  private fun failClient(id: Int, message: String) {
    val client = clients.remove(id) ?: return
    main.removeCallbacks(client.timeout)
    client.result?.let { Ui.error(it, "connect_failed", message) }
    client.result = null
    client.link.finish(if (Pipes.get(id) != null) message else null)
    client.gatt.close()
  }

  private val serverCallback = object : BluetoothGattServerCallback() {
    override fun onServiceAdded(status: Int, service: BluetoothGattService) = Ui.run {
      pendingService?.invoke()
      pendingService = null
    }

    override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) = Ui.run {
      if (newState == BluetoothProfile.STATE_DISCONNECTED) {
        serverMtu.remove(device.address)
        serverLinks.remove(device.address)?.finish(null)
      }
    }

    override fun onMtuChanged(device: BluetoothDevice, mtu: Int) = Ui.run {
      serverMtu[device.address] = mtu
      serverLinks[device.address]?.maxPayload = mtu - 3
    }

    override fun onDescriptorWriteRequest(
      device: BluetoothDevice,
      requestId: Int,
      descriptor: BluetoothGattDescriptor,
      preparedWrite: Boolean,
      responseNeeded: Boolean,
      offset: Int,
      value: ByteArray?,
    ) {
      if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
      if (descriptor.uuid != CCCD_UUID) return
      val subscribed = value?.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == true
      Ui.run { if (subscribed) openServerLink(device) else serverLinks.remove(device.address)?.finish(null) }
    }

    override fun onCharacteristicWriteRequest(
      device: BluetoothDevice,
      requestId: Int,
      characteristic: BluetoothGattCharacteristic,
      preparedWrite: Boolean,
      responseNeeded: Boolean,
      offset: Int,
      value: ByteArray?,
    ) {
      if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
      if (characteristic.uuid != RX_UUID || value == null) return
      Ui.run { serverLinks[device.address]?.receive(value) }
    }

    override fun onNotificationSent(device: BluetoothDevice, status: Int) =
      Ui.run { serverLinks[device.address]?.sent(status == BluetoothGatt.GATT_SUCCESS) }
  }

  private fun openServerLink(device: BluetoothDevice) {
    if (serverLinks.containsKey(device.address)) return
    val id = Pipes.newId()
    val link = BleLink(id, name, emit, waitsForAck = true, send = { chunk -> notify(device, chunk) }) {
      server?.cancelConnection(device)
    }
    serverMtu[device.address]?.let { link.maxPayload = it - 3 }
    serverLinks[device.address] = link
    Pipes.add(id, link)
    emit(mapOf("event" to "incoming", "transport" to name, "channel" to id))
  }

  private fun notify(device: BluetoothDevice, chunk: ByteArray): Boolean {
    val srv = server ?: return false
    val characteristic = tx ?: return false
    return if (Build.VERSION.SDK_INT >= 33) {
      srv.notifyCharacteristicChanged(device, characteristic, false, chunk) == BluetoothStatusCodes.SUCCESS
    } else {
      @Suppress("DEPRECATION")
      characteristic.value = chunk
      @Suppress("DEPRECATION")
      srv.notifyCharacteristicChanged(device, characteristic, false)
    }
  }

  private fun sighting(event: String, endpoint: String, id: String) =
    mapOf("event" to event, "transport" to name, "endpoint" to endpoint, "info" to id)

  private companion object {
    // Fixed characteristic UUIDs; the service UUID is what's per-app.
    val RX_UUID: UUID = UUID.fromString("4f4c0001-6f66-466c-896e-6b0000000001")
    val TX_UUID: UUID = UUID.fromString("4f4c0002-6f66-466c-896e-6b0000000002")
    val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    const val CONNECT_TIMEOUT_MS = 15_000L
    const val SWEEP_MS = 5_000L
    const val LOST_AFTER_MS = 15_000L
  }
}

/**
 * Turns a byte stream into BLE-sized chunks and back. Each chunk starts with
 * one byte: DATA, or CLOSE so either side can hang up (an iPhone acting as
 * the server has no way to drop a connected central).
 */
internal class BleLink(
  private val id: Int,
  private val transport: String,
  private val emit: Emit,
  private val waitsForAck: Boolean,
  private val send: (ByteArray) -> Boolean,
  private val disconnect: () -> Unit,
) : Pipe {
  /** Bytes per chunk the link can carry, header included. ATT_MTU - 3. */
  var maxPayload = 20

  private val queue = ArrayDeque<Pair<ByteArray, Result?>>()
  private var busy = false
  private var closed = false

  override fun write(bytes: ByteArray, result: Result) = Ui.run {
    if (closed) {
      result.error("closed", "Connection is closed", null)
      return@run
    }
    // ATT caps an attribute value at 512 bytes whatever the MTU, and the
    // stack throws rather than splitting a longer notification.
    val size = (minOf(maxPayload, MAX_ATTRIBUTE) - 1).coerceAtLeast(1)
    var offset = 0
    while (offset < bytes.size) {
      val end = minOf(bytes.size, offset + size)
      val chunk = ByteArray(end - offset + 1).also {
        it[0] = DATA
        bytes.copyInto(it, 1, offset, end)
      }
      queue.addLast(chunk to if (end == bytes.size) result else null)
      offset = end
    }
    if (bytes.isEmpty()) result.success(null)
    pump()
  }

  /** The peer acknowledged the last chunk. */
  fun sent(ok: Boolean) {
    busy = false
    val (_, result) = queue.removeFirstOrNull() ?: return
    if (!ok) {
      result?.error("write_failed", "Bluetooth LE write failed", null)
      finish("Bluetooth LE write failed")
      return
    }
    result?.success(null)
    pump()
  }

  fun receive(chunk: ByteArray) {
    if (chunk.isEmpty() || closed) return
    when (chunk[0]) {
      DATA -> emit(mapOf("event" to "data", "transport" to transport, "channel" to id, "bytes" to chunk.copyOfRange(1, chunk.size)))
      CLOSE -> finish(null)
    }
  }

  override fun close() = Ui.run {
    if (closed) return@run
    queue.clear()
    runCatching { send(byteArrayOf(CLOSE)) }
    // Give the CLOSE chunk a moment to leave before dropping the link.
    Handler(Looper.getMainLooper()).postDelayed({ finish(null) }, 300)
  }

  fun finish(error: String?) {
    if (closed) return
    closed = true
    Pipes.remove(id)
    queue.forEach { (_, result) -> result?.error("closed", "Connection closed", null) }
    queue.clear()
    disconnect()
    emit(mapOf("event" to "closed", "transport" to transport, "channel" to id, "error" to error))
  }

  private fun pump() {
    while (!busy && !closed) {
      val (chunk, result) = queue.firstOrNull() ?: return
      val accepted = try {
        send(chunk)
      } catch (e: RuntimeException) {
        // The stack throws on things like a dropped link mid-write.
        finish("Bluetooth LE write failed: ${e.message}")
        return
      }
      if (!accepted) {
        // The stack is busy (another GATT operation in flight); retry shortly.
        Handler(Looper.getMainLooper()).postDelayed({ pump() }, 20)
        return
      }
      if (waitsForAck) {
        busy = true
        return
      }
      queue.removeFirst()
      result?.success(null)
    }
  }

  private companion object {
    const val DATA: Byte = 0
    const val CLOSE: Byte = 1
    const val MAX_ATTRIBUTE = 512
  }
}
