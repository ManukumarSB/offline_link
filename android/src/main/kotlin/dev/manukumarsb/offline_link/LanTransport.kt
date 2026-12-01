package dev.manukumarsb.offline_link

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import io.flutter.plugin.common.MethodChannel.Result
import java.net.Inet4Address
import java.util.ArrayDeque

/**
 * Bonjour / DNS-SD through NsdManager. Only discovery lives here: Dart owns
 * the server socket and opens client sockets itself, so there's no byte
 * bridging for LAN.
 */
internal class LanTransport(context: Context, private val emit: Emit) : LinkTransport {
  override val name = "lan"

  private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
  private val wifi = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as WifiManager
  private var registration: NsdManager.RegistrationListener? = null
  private var discovery: NsdManager.DiscoveryListener? = null
  private var multicastLock: WifiManager.MulticastLock? = null
  private val found = HashMap<String, NsdServiceInfo>()

  // Before Android 14, NsdManager rejects a second resolve while one is
  // running (FAILURE_ALREADY_ACTIVE), so resolves go one at a time.
  private val resolveQueue = ArrayDeque<Pair<NsdServiceInfo, Result>>()
  private var resolving = false

  override fun permissions() = emptyArray<String>()

  // TODO: Android 17 adds a runtime local-network permission for apps
  // targeting it; check and request it here once it's final.
  override fun support() = status("available")

  override fun advertise(args: Map<String, Any?>, result: Result) {
    stopAdvertising()
    val info = NsdServiceInfo().apply {
      serviceName = args["info"] as String
      serviceType = serviceType(args)
      port = args["port"] as Int
    }
    var replied = false
    val listener = object : NsdManager.RegistrationListener {
      override fun onServiceRegistered(info: NsdServiceInfo) {
        if (!replied) {
          replied = true
          Ui.success(result)
        }
      }

      override fun onRegistrationFailed(info: NsdServiceInfo, code: Int) {
        registration = null
        if (!replied) {
          replied = true
          Ui.error(result, "advertise_failed", "NSD registration failed ($code)")
        }
      }

      override fun onServiceUnregistered(info: NsdServiceInfo) {}

      override fun onUnregistrationFailed(info: NsdServiceInfo, code: Int) {}
    }
    registration = listener
    nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
  }

  override fun stopAdvertising() {
    registration?.let { runCatching { nsd.unregisterService(it) } }
    registration = null
  }

  override fun startDiscovery(args: Map<String, Any?>, result: Result) {
    stopDiscovery()
    // Some phones drop incoming multicast (and so mDNS) without this.
    multicastLock = wifi.createMulticastLock("offline_link").apply {
      setReferenceCounted(false)
      acquire()
    }
    var replied = false
    val listener = object : NsdManager.DiscoveryListener {
      override fun onDiscoveryStarted(type: String) {
        if (!replied) {
          replied = true
          Ui.success(result)
        }
      }

      override fun onStartDiscoveryFailed(type: String, code: Int) {
        discovery = null
        if (!replied) {
          replied = true
          Ui.error(result, "discovery_failed", "NSD discovery failed ($code)")
        }
      }

      override fun onServiceFound(info: NsdServiceInfo) {
        Ui.run {
          found[info.serviceName] = info
          emit(sighting("found", info.serviceName))
        }
      }

      override fun onServiceLost(info: NsdServiceInfo) {
        Ui.run {
          found.remove(info.serviceName)
          emit(sighting("lost", info.serviceName))
        }
      }

      override fun onDiscoveryStopped(type: String) {}

      override fun onStopDiscoveryFailed(type: String, code: Int) {}
    }
    discovery = listener
    nsd.discoverServices(serviceType(args), NsdManager.PROTOCOL_DNS_SD, listener)
  }

  override fun stopDiscovery() {
    discovery?.let { runCatching { nsd.stopServiceDiscovery(it) } }
    discovery = null
    multicastLock?.release()
    multicastLock = null
    found.clear()
  }

  override fun resolve(endpoint: String, result: Result) {
    val info = found[endpoint]
    if (info == null) {
      result.error("not_found", "$endpoint is no longer visible", null)
      return
    }
    resolveQueue.add(info to result)
    resolveNext()
  }

  private fun resolveNext() {
    if (resolving) return
    val (info, result) = resolveQueue.poll() ?: return
    resolving = true
    @Suppress("DEPRECATION") // registerServiceInfoCallback is API 34+.
    nsd.resolveService(
      info,
      object : NsdManager.ResolveListener {
        override fun onServiceResolved(resolved: NsdServiceInfo) {
          val host = hostOf(resolved)
          if (host == null) {
            Ui.error(result, "resolve_failed", "No address for ${info.serviceName}")
          } else {
            Ui.success(result, mapOf("host" to host, "port" to resolved.port))
          }
          done()
        }

        override fun onResolveFailed(failed: NsdServiceInfo, code: Int) {
          Ui.error(result, "resolve_failed", "Could not resolve ${info.serviceName} ($code)")
          done()
        }

        private fun done() = Ui.run {
          resolving = false
          resolveNext()
        }
      },
    )
  }

  /** Prefers IPv4: Dart sockets don't take scoped link-local IPv6 addresses. */
  private fun hostOf(info: NsdServiceInfo): String? {
    if (Build.VERSION.SDK_INT >= 34) {
      val all = info.hostAddresses
      return (all.firstOrNull { it is Inet4Address } ?: all.firstOrNull())?.hostAddress
    }
    @Suppress("DEPRECATION")
    return info.host?.hostAddress
  }

  private fun serviceType(args: Map<String, Any?>) = "_${args["service"]}._tcp"

  private fun sighting(event: String, instance: String) =
    mapOf("event" to event, "transport" to name, "endpoint" to instance, "info" to instance)

  override fun dispose() {
    stopAdvertising()
    stopDiscovery()
    resolveQueue.clear()
  }
}
