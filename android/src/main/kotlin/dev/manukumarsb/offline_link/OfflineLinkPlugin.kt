package dev.manukumarsb.offline_link

import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result
import io.flutter.plugin.common.PluginRegistry

/** Routes Dart calls to the right transport and owns the event stream. */
class OfflineLinkPlugin :
  FlutterPlugin,
  MethodChannel.MethodCallHandler,
  EventChannel.StreamHandler,
  ActivityAware,
  PluginRegistry.RequestPermissionsResultListener {

  private lateinit var methods: MethodChannel
  private lateinit var events: EventChannel
  private lateinit var context: Context
  private lateinit var transports: Map<String, LinkTransport>
  private var sink: EventChannel.EventSink? = null
  private var activity: ActivityPluginBinding? = null
  private val permissionRequests = HashMap<Int, Pair<LinkTransport, Result>>()
  private var nextRequestCode = REQUEST_CODE_BASE

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    context = binding.applicationContext
    val emit: Emit = { event -> Ui.run { sink?.success(event) } }
    transports = listOf(
      AwareTransport(context, emit),
      LanTransport(context, emit),
      BleTransport(context, emit),
    ).associateBy { it.name }
    methods = MethodChannel(binding.binaryMessenger, "dev.manukumarsb.offline_link")
    methods.setMethodCallHandler(this)
    events = EventChannel(binding.binaryMessenger, "dev.manukumarsb.offline_link/events")
    events.setStreamHandler(this)
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    methods.setMethodCallHandler(null)
    events.setStreamHandler(null)
    transports.values.forEach { it.dispose() }
    Pipes.closeAll()
  }

  override fun onMethodCall(call: MethodCall, result: Result) {
    val transport = transports[call.argument<String>("transport")]
    if (transport == null) {
      result.error("bad_transport", "Unknown transport ${call.argument<String>("transport")}", null)
      return
    }
    @Suppress("UNCHECKED_CAST")
    val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
    try {
      when (call.method) {
        "support" -> result.success(supportOf(transport))
        "requestPermission" -> requestPermission(transport, result)
        "advertise" -> transport.advertise(args, result)
        "stopAdvertising" -> {
          transport.stopAdvertising()
          result.success(null)
        }
        "startDiscovery" -> transport.startDiscovery(args, result)
        "stopDiscovery" -> {
          transport.stopDiscovery()
          result.success(null)
        }
        "connect" -> transport.connect(args["endpoint"] as String, result)
        "resolve" -> transport.resolve(args["endpoint"] as String, result)
        "send" -> {
          val pipe = Pipes.get(args["channel"] as Int)
          if (pipe == null) {
            result.error("closed", "Connection is closed", null)
          } else {
            pipe.write(args["bytes"] as ByteArray, result)
          }
        }
        "close" -> {
          Pipes.remove(args["channel"] as Int)?.close()
          result.success(null)
        }
        "dispose" -> {
          transport.dispose()
          result.success(null)
        }
        else -> result.notImplemented()
      }
    } catch (e: SecurityException) {
      // Thrown when a permission was revoked between support() and the call.
      result.error("permission", e.message, null)
    }
  }

  private fun supportOf(transport: LinkTransport): Map<String, Any?> {
    val base = transport.support()
    if (base["status"] != "available") return base
    return if (missing(transport).isEmpty()) {
      base
    } else {
      status("needsPermission", "Needs ${missing(transport).joinToString { it.substringAfterLast('.') }}")
    }
  }

  private fun missing(transport: LinkTransport) = transport.permissions().filter {
    context.checkSelfPermission(it) != PackageManager.PERMISSION_GRANTED
  }

  private fun requestPermission(transport: LinkTransport, result: Result) {
    val needed = missing(transport)
    val current: Activity? = activity?.activity
    if (needed.isEmpty() || current == null) {
      result.success(supportOf(transport))
      return
    }
    val code = nextRequestCode
    nextRequestCode = if (code >= REQUEST_CODE_BASE + 0xff) REQUEST_CODE_BASE else code + 1
    permissionRequests[code] = transport to result
    current.requestPermissions(needed.toTypedArray(), code)
  }

  override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray): Boolean {
    val (transport, result) = permissionRequests.remove(code) ?: return false
    result.success(supportOf(transport))
    return true
  }

  override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
    sink = events
  }

  override fun onCancel(arguments: Any?) {
    sink = null
  }

  override fun onAttachedToActivity(binding: ActivityPluginBinding) {
    activity = binding
    binding.addRequestPermissionsResultListener(this)
  }

  override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

  override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

  override fun onDetachedFromActivity() {
    activity?.removeRequestPermissionsResultListener(this)
    activity = null
  }

  private companion object {
    // Away from 0 so we don't collide with the app's own request codes, and
    // within 16 bits, which FragmentActivity insists on.
    const val REQUEST_CODE_BASE = 0x4f4c
  }
}
