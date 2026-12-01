package dev.manukumarsb.offline_link

import io.flutter.plugin.common.MethodChannel.Result

/**
 * Placeholder until the GATT transport lands, so `support()` gives an honest
 * answer instead of a missing-plugin error.
 */
// TODO: GATT server + client with MTU-sized chunks, same UUIDs as iOS.
internal class BleTransport : LinkTransport {
  override val name = "ble"

  override fun permissions() = emptyArray<String>()

  override fun support() = status("unsupported", "Bluetooth LE isn't implemented yet")

  override fun advertise(args: Map<String, Any?>, result: Result) = notYet(result)

  override fun stopAdvertising() {}

  override fun startDiscovery(args: Map<String, Any?>, result: Result) = notYet(result)

  override fun stopDiscovery() {}

  override fun dispose() {}

  private fun notYet(result: Result) = result.error("unsupported", "Bluetooth LE isn't implemented yet", null)
}
