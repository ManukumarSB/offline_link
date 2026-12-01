package dev.manukumarsb.offline_link

import android.Manifest
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.wifi.aware.AttachCallback
import android.net.wifi.aware.DiscoverySessionCallback
import android.net.wifi.aware.PeerHandle
import android.net.wifi.aware.PublishConfig
import android.net.wifi.aware.PublishDiscoverySession
import android.net.wifi.aware.SubscribeConfig
import android.net.wifi.aware.SubscribeDiscoverySession
import android.net.wifi.aware.WifiAwareManager
import android.net.wifi.aware.WifiAwareNetworkInfo
import android.net.wifi.aware.WifiAwareNetworkSpecifier
import android.net.wifi.aware.WifiAwareSession
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.annotation.RequiresApi
import io.flutter.plugin.common.MethodChannel.Result
import java.io.IOException
import java.net.Inet6Address
import java.net.ServerSocket
import java.net.SocketTimeoutException

/**
 * Wi-Fi Aware (NAN). Every phone both publishes and subscribes under the
 * service name, so either side can start a connection.
 *
 * Connecting, from the subscriber's side:
 *  1. send the publisher "c:<id>" over the discovery session;
 *  2. the publisher opens a server socket, requests the data path as the
 *     responder with that port, and answers "r:<id>";
 *  3. we request the data path as the initiator; once it's up, the network
 *     tells us the publisher's IPv6 address and port, and we connect a socket
 *     through that network.
 * Both data path requests use a passphrase, so the link is encrypted by the
 * Wi-Fi hardware.
 */
internal class AwareTransport(private val context: Context, private val emit: Emit) : LinkTransport {
  override val name = "aware"

  private val main = Handler(Looper.getMainLooper())
  private val manager: WifiAwareManager? =
    if (Build.VERSION.SDK_INT >= 29 && context.packageManager.hasSystemFeature(PackageManager.FEATURE_WIFI_AWARE)) {
      context.getSystemService(Context.WIFI_AWARE_SERVICE) as WifiAwareManager?
    } else {
      null
    }
  private val connectivity = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager

  private var session: WifiAwareSession? = null
  private var publish: PublishDiscoverySession? = null
  private var subscribe: SubscribeDiscoverySession? = null
  private var service: String? = null
  private val peers = HashMap<String, PeerHandle>()
  private val pending = HashMap<Int, PendingConnect>()
  private val callbacks = HashMap<Int, ConnectivityManager.NetworkCallback>()
  private var stateReceiver: BroadcastReceiver? = null

  private class PendingConnect(val peer: PeerHandle, val result: Result, val timeout: Runnable)

  override fun permissions(): Array<String> = when {
    Build.VERSION.SDK_INT >= 33 -> arrayOf(Manifest.permission.NEARBY_WIFI_DEVICES)
    else -> arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
  }

  override fun support(): Map<String, Any?> = when {
    Build.VERSION.SDK_INT < 29 -> status("unsupported", "Needs Android 10 or newer")
    manager == null -> status("unsupported", "This phone has no Wi-Fi Aware hardware")
    !manager.isAvailable -> status("disabled", "Turn on Wi-Fi (and off hotspot) to use Wi-Fi Aware")
    else -> status("available")
  }

  override fun advertise(args: Map<String, Any?>, result: Result) {
    if (Build.VERSION.SDK_INT < 29) return unsupported(result)
    withSession(args, result) { s -> startPublish(s, args, result) }
  }

  override fun startDiscovery(args: Map<String, Any?>, result: Result) {
    if (Build.VERSION.SDK_INT < 29) return unsupported(result)
    withSession(args, result) { s -> startSubscribe(s, args, result) }
  }

  override fun stopAdvertising() {
    publish?.close()
    publish = null
    detachIfIdle()
  }

  override fun stopDiscovery() {
    subscribe?.close()
    subscribe = null
    peers.clear()
    detachIfIdle()
  }

  override fun connect(endpoint: String, result: Result) {
    val sub = subscribe
    val peer = peers[endpoint]
    if (Build.VERSION.SDK_INT < 29 || sub == null || peer == null) {
      result.error("not_found", "Peer is no longer visible over Wi-Fi Aware", null)
      return
    }
    val id = Pipes.newId()
    val timeout = Runnable {
      pending.remove(id)?.let { Ui.error(it.result, "timeout", "Peer didn't answer the Wi-Fi Aware connect request") }
    }
    pending[id] = PendingConnect(peer, result, timeout)
    main.postDelayed(timeout, CONNECT_TIMEOUT_MS)
    sub.sendMessage(peer, id, "c:$id".toByteArray())
  }

  override fun dispose() {
    pending.values.forEach {
      main.removeCallbacks(it.timeout)
      Ui.error(it.result, "disposed", "Wi-Fi Aware was stopped")
    }
    pending.clear()
    callbacks.values.forEach { runCatching { connectivity.unregisterNetworkCallback(it) } }
    callbacks.clear()
    publish?.close()
    subscribe?.close()
    publish = null
    subscribe = null
    session?.close()
    session = null
    stateReceiver?.let { runCatching { context.unregisterReceiver(it) } }
    stateReceiver = null
  }

  private fun withSession(args: Map<String, Any?>, result: Result, then: (WifiAwareSession) -> Unit) {
    service = args["service"] as String
    watchAvailability()
    session?.let { return then(it) }
    val m = manager ?: return unsupported(result)
    m.attach(
      object : AttachCallback() {
        override fun onAttached(s: WifiAwareSession) {
          session = s
          then(s)
        }

        override fun onAttachFailed() {
          Ui.error(result, "attach_failed", "Could not start Wi-Fi Aware")
        }
      },
      main,
    )
  }

  // Wi-Fi Aware drops every session when it becomes unavailable (Wi-Fi off,
  // hotspot on). Tell Dart the peers are gone rather than leave stale ones.
  private fun watchAvailability() {
    if (stateReceiver != null) return
    val receiver = object : BroadcastReceiver() {
      override fun onReceive(c: Context, i: Intent) {
        if (manager?.isAvailable == true) return
        peers.keys.forEach { emit(sighting("lost", it, null)) }
        peers.clear()
        publish = null
        subscribe = null
        session = null
      }
    }
    stateReceiver = receiver
    val filter = IntentFilter(WifiAwareManager.ACTION_WIFI_AWARE_STATE_CHANGED)
    if (Build.VERSION.SDK_INT >= 33) {
      context.registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
    } else {
      context.registerReceiver(receiver, filter)
    }
  }

  private fun startPublish(s: WifiAwareSession, args: Map<String, Any?>, result: Result) {
    publish?.close()
    val config = PublishConfig.Builder()
      .setServiceName(args["service"] as String)
      .setServiceSpecificInfo((args["info"] as String).toByteArray())
      .build()
    var replied = false
    s.publish(
      config,
      object : DiscoverySessionCallback() {
        override fun onPublishStarted(ps: PublishDiscoverySession) {
          publish = ps
          if (!replied) {
            replied = true
            result.success(null)
          }
        }

        override fun onSessionConfigFailed() {
          if (!replied) {
            replied = true
            result.error("advertise_failed", "Wi-Fi Aware publish failed", null)
          }
        }

        override fun onMessageReceived(peer: PeerHandle, message: ByteArray) {
          val text = String(message)
          if (text.startsWith("c:") && Build.VERSION.SDK_INT >= 29) {
            text.substring(2).toIntOrNull()?.let { accept(peer, it) }
          }
        }
      },
      main,
    )
  }

  private fun startSubscribe(s: WifiAwareSession, args: Map<String, Any?>, result: Result) {
    subscribe?.close()
    peers.clear()
    val config = SubscribeConfig.Builder().setServiceName(args["service"] as String).build()
    var replied = false
    s.subscribe(
      config,
      object : DiscoverySessionCallback() {
        override fun onSubscribeStarted(ss: SubscribeDiscoverySession) {
          subscribe = ss
          if (!replied) {
            replied = true
            result.success(null)
          }
        }

        override fun onSessionConfigFailed() {
          if (!replied) {
            replied = true
            result.error("discovery_failed", "Wi-Fi Aware subscribe failed", null)
          }
        }

        override fun onServiceDiscovered(peer: PeerHandle, info: ByteArray?, filter: List<ByteArray>?) {
          val endpoint = endpointOf(peer)
          peers[endpoint] = peer
          emit(sighting("found", endpoint, info?.let { String(it) }))
        }

        override fun onServiceLost(peer: PeerHandle, reason: Int) {
          val endpoint = endpointOf(peer)
          if (peers.remove(endpoint) != null) emit(sighting("lost", endpoint, null))
        }

        override fun onMessageReceived(peer: PeerHandle, message: ByteArray) {
          val text = String(message)
          if (text.startsWith("r:") && Build.VERSION.SDK_INT >= 29) {
            text.substring(2).toIntOrNull()?.let { initiate(it) }
          }
        }
      },
      main,
    )
  }

  /** Publisher side of a connect: become the data path responder. */
  @RequiresApi(29)
  private fun accept(peer: PeerHandle, id: Int) {
    val ps = publish ?: return
    val server = try {
      ServerSocket(0).apply { soTimeout = CONNECT_TIMEOUT_MS.toInt() }
    } catch (e: IOException) {
      return
    }
    val spec = WifiAwareNetworkSpecifier.Builder(ps, peer)
      .setPskPassphrase(passphrase())
      .setPort(server.localPort)
      .build()
    var accepting = false
    val callback = object : ConnectivityManager.NetworkCallback() {
      override fun onAvailable(network: Network) {
        if (accepting) return
        accepting = true
        Thread({ acceptOne(id, server) }, "offline_link-accept-$id").start()
      }

      override fun onUnavailable() {
        runCatching { server.close() }
        callbacks.remove(id)
      }

      override fun onLost(network: Network) = release(id)
    }
    callbacks[id] = callback
    connectivity.requestNetwork(request(spec), callback, CONNECT_TIMEOUT_MS.toInt())
    ps.sendMessage(peer, id, "r:$id".toByteArray())
  }

  private fun acceptOne(id: Int, server: ServerSocket) {
    try {
      // The server socket listens on every interface for a moment, so only
      // take a link-local IPv6 peer, which is what the Aware interface uses.
      while (true) {
        val socket = server.accept()
        if (socket.inetAddress is Inet6Address && socket.inetAddress.isLinkLocalAddress) {
          val pipe = SocketPipe(id, name, socket, emit) { Ui.run { release(id) } }
          Pipes.add(id, pipe)
          emit(mapOf("event" to "incoming", "transport" to name, "channel" to id))
          pipe.start()
          return
        }
        socket.close()
      }
    } catch (_: SocketTimeoutException) {
      Ui.run { release(id) }
    } catch (_: IOException) {
      Ui.run { release(id) }
    } finally {
      runCatching { server.close() }
    }
  }

  /** Subscriber side, after the publisher said it's ready. */
  @RequiresApi(29)
  private fun initiate(id: Int) {
    val connect = pending[id] ?: return
    val ss = subscribe ?: return fail(id, "Wi-Fi Aware discovery stopped")
    val spec = WifiAwareNetworkSpecifier.Builder(ss, connect.peer)
      .setPskPassphrase(passphrase())
      .build()
    var connecting = false
    val callback = object : ConnectivityManager.NetworkCallback() {
      override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) {
        val info = caps.transportInfo as? WifiAwareNetworkInfo ?: return
        val address = info.peerIpv6Addr ?: return
        if (connecting || info.port <= 0) return
        connecting = true
        Thread({ openSocket(id, network, address, info.port) }, "offline_link-connect-$id").start()
      }

      override fun onUnavailable() = fail(id, "Wi-Fi Aware data path was refused or timed out")

      override fun onLost(network: Network) = release(id)
    }
    callbacks[id] = callback
    connectivity.requestNetwork(request(spec), callback, CONNECT_TIMEOUT_MS.toInt())
  }

  private fun openSocket(id: Int, network: Network, address: Inet6Address, port: Int) {
    try {
      val socket = network.socketFactory.createSocket(address, port)
      val pipe = SocketPipe(id, name, socket, emit) { Ui.run { release(id) } }
      Pipes.add(id, pipe)
      pipe.start()
      Ui.run {
        pending.remove(id)?.let {
          main.removeCallbacks(it.timeout)
          it.result.success(id)
        }
      }
    } catch (e: IOException) {
      Ui.run { fail(id, "Could not open a socket over Wi-Fi Aware: ${e.message}") }
    }
  }

  private fun fail(id: Int, message: String) {
    pending.remove(id)?.let {
      main.removeCallbacks(it.timeout)
      Ui.error(it.result, "connect_failed", message)
    }
    release(id)
  }

  /** Drops the data path for [id]; the OS tears the NDP down once nobody holds it. */
  private fun release(id: Int) {
    callbacks.remove(id)?.let { runCatching { connectivity.unregisterNetworkCallback(it) } }
    Pipes.remove(id)?.close()
  }

  private fun detachIfIdle() {
    if (publish == null && subscribe == null && callbacks.isEmpty()) {
      session?.close()
      session = null
    }
  }

  private fun request(spec: WifiAwareNetworkSpecifier) = NetworkRequest.Builder()
    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI_AWARE)
    .setNetworkSpecifier(spec)
    .build()

  // Shared by every phone using this service name. It keeps strangers' radios
  // out of the link, but anyone who knows the service name can derive it.
  // TODO: let apps pass their own passphrase.
  private fun passphrase() = "offline_link:${service ?: ""}"

  // PeerHandle has no public id, but its hashCode is the per-session peer id.
  private fun endpointOf(peer: PeerHandle) = peer.hashCode().toString()

  private fun sighting(event: String, endpoint: String, info: String?) =
    mapOf("event" to event, "transport" to name, "endpoint" to endpoint, "info" to info)

  private fun unsupported(result: Result) =
    result.error("unsupported", support()["reason"] as String? ?: "Wi-Fi Aware is unavailable", null)

  private companion object {
    const val CONNECT_TIMEOUT_MS = 15_000L
  }
}
