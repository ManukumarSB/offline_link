package dev.manukumarsb.offline_link

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel.Result
import java.io.IOException
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicInteger

/** Sends an event map to Dart. Safe to call from any thread. */
typealias Emit = (Map<String, Any?>) -> Unit

/** What the plugin needs from each transport. Mirrors LinkTransport in Dart. */
internal interface LinkTransport {
  val name: String

  /** Runtime permissions this transport needs on this Android version. */
  fun permissions(): Array<String>

  /** Status map: {"status": ..., "reason": ...}. Permissions are checked by the plugin. */
  fun support(): Map<String, Any?>

  fun advertise(args: Map<String, Any?>, result: Result)
  fun stopAdvertising()
  fun startDiscovery(args: Map<String, Any?>, result: Result)
  fun stopDiscovery()

  /** Opens a pipe to [endpoint] and replies with its channel id. */
  fun connect(endpoint: String, result: Result) {
    result.error("unsupported", "$name has no native connect", null)
  }

  /** LAN only: where to open a Dart socket to. */
  fun resolve(endpoint: String, result: Result) {
    result.error("unsupported", "$name has nothing to resolve", null)
  }

  fun dispose()
}

internal fun status(name: String, reason: String? = null) = mapOf("status" to name, "reason" to reason)

/** Results must be delivered on the platform thread. */
internal object Ui {
  private val main = Handler(Looper.getMainLooper())

  fun run(block: () -> Unit) {
    if (Looper.myLooper() == Looper.getMainLooper()) block() else main.post(block)
  }

  fun success(result: Result, value: Any? = null) = run { result.success(value) }

  fun error(result: Result, code: String, message: String?) = run { result.error(code, message, null) }
}

/** One open byte pipe, whatever transport it runs over. */
internal interface Pipe {
  fun write(bytes: ByteArray, result: Result)
  fun close()
}

/** Every open pipe, so send/close calls from Dart find theirs by id. */
internal object Pipes {
  private val nextId = AtomicInteger(1)
  private val open = ConcurrentHashMap<Int, Pipe>()

  fun newId(): Int = nextId.getAndIncrement()

  fun add(id: Int, pipe: Pipe) {
    open[id] = pipe
  }

  fun remove(id: Int): Pipe? = open.remove(id)

  fun get(id: Int): Pipe? = open[id]

  fun closeAll() {
    open.keys.toList().forEach { remove(it)?.close() }
  }
}

/**
 * Bridges a connected socket to Dart: a reader thread forwards incoming bytes
 * as "data" events, and writes are queued on their own thread so a slow peer
 * never blocks the platform thread.
 */
internal class SocketPipe(
  private val id: Int,
  private val transport: String,
  private val socket: Socket,
  private val emit: Emit,
  private val onClosed: () -> Unit = {},
) : Pipe {
  private val writer = Executors.newSingleThreadExecutor()
  @Volatile private var closed = false

  fun start() {
    Thread({ readLoop() }, "offline_link-read-$id").apply { isDaemon = true }.start()
  }

  private fun readLoop() {
    val buffer = ByteArray(64 * 1024)
    var error: String? = null
    try {
      val input = socket.getInputStream()
      while (!closed) {
        val n = input.read(buffer)
        if (n < 0) break
        if (n > 0) {
          emit(mapOf("event" to "data", "transport" to transport, "channel" to id, "bytes" to buffer.copyOf(n)))
        }
      }
    } catch (e: IOException) {
      if (!closed) error = e.message ?: e.javaClass.simpleName
    }
    finish(error)
  }

  override fun write(bytes: ByteArray, result: Result) {
    writer.execute {
      try {
        socket.getOutputStream().apply {
          write(bytes)
          flush()
        }
        Ui.success(result)
      } catch (e: IOException) {
        Ui.error(result, "write_failed", e.message)
        finish(e.message)
      }
    }
  }

  override fun close() {
    finish(null)
  }

  private fun finish(error: String?) {
    synchronized(this) {
      if (closed) return
      closed = true
    }
    Pipes.remove(id)
    try {
      socket.close()
    } catch (_: IOException) {
    }
    writer.shutdown()
    onClosed()
    emit(mapOf("event" to "closed", "transport" to transport, "channel" to id, "error" to error))
  }
}
