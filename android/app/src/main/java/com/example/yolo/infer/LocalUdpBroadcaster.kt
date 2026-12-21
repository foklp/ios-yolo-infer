package com.example.yolo.infer

import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/**
 * 本地 UDP 最新结果广播。编码后的包放在容量为 1 的覆盖槽里，旧包直接丢弃。
 * 独立线程执行 DatagramSocket.send，不阻塞 iOS 推理线程。
 */
class LocalUdpBroadcaster(
    private val host: String = LocalBroadcastProtocol.HOST,
    private val port: Int = LocalBroadcastProtocol.PORT
) {
    var onPacketSent: (() -> Unit)? = null

    private val slot = LatestValueSlot<ByteArray>()
    private val stateLock = Object()
    private val sentCount = AtomicLong()
    private var socket: DatagramSocket? = null
    private var worker: Thread? = null
    private var lastValidResultNs = System.nanoTime()
    private var lastEmptyQueuedNs = 0L

    @Volatile
    var running = false
        private set

    val totalSent: Long get() = sentCount.get()

    fun start() {
        if (running) return
        val address = InetAddress.getByName(host)
        val udp = DatagramSocket().apply {
            broadcast = false
        }
        socket = udp
        lastValidResultNs = System.nanoTime()
        lastEmptyQueuedNs = 0L
        running = true
        worker = thread(name = "local-yolo-udp") {
            val addressCopy = address
            while (running) {
                val packet = slot.awaitTake(50)
                if (packet != null) {
                    try {
                        udp.send(DatagramPacket(packet, packet.size, addressCopy, port))
                        sentCount.incrementAndGet()
                        onPacketSent?.invoke()
                    } catch (_: Exception) {
                        if (!running) break
                        // 本地 UDP 失败不重试旧包，等下一帧最新结果。
                    }
                }
                queueEmptyIfNeeded()
            }
        }
    }

    /** 每收到一个被接受的 iOS 回包就覆盖广播内容，包括 count=0。 */
    fun submit(tsMs: Long, targets: List<LocalBroadcastProtocol.Target>) {
        if (!running) return
        val packet = LocalBroadcastProtocol.encode(tsMs, targets)
        synchronized(stateLock) {
            lastValidResultNs = System.nanoTime()
            slot.put(packet)
        }
    }

    /** 无有效结果超过 100ms 后，以 50ms 间隔持续发空包，避免下游沿用旧目标。 */
    private fun queueEmptyIfNeeded() {
        if (!running) return
        synchronized(stateLock) {
            val now = System.nanoTime()
            if (now - lastValidResultNs > 100_000_000L &&
                now - lastEmptyQueuedNs >= 50_000_000L
            ) {
                slot.put(LocalBroadcastProtocol.encodeEmpty(System.currentTimeMillis()))
                lastEmptyQueuedNs = now
            }
        }
    }

    fun stop() {
        running = false
        worker?.interrupt()
        runCatching { socket?.close() }
        socket = null
        worker = null
        slot.clear()
    }
}
