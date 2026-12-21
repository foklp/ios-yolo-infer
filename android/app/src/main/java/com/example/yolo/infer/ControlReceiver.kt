package com.example.yolo.infer

import android.util.Log
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.net.SocketException
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/**
 * 控制通道接收端：独立线程绑定 UDP 10002，收 iOS 发来的 dx/dy 与按键事件。
 *
 * 只保留最新事件（不排队、不阻塞），当前阶段仅打日志 + 更新面板，
 * 不注入触控。采集与推理链路完全不受影响。
 */
class ControlReceiver private constructor() {

    companion object {
        private const val TAG = "CoreSight"

        data class State(
            val listening: Boolean = false,
            val status: String = "未启动",
            val peer: String = "-",
            val lastEvent: ControlProtocol.Event? = null,
            val recvFps: Double = 0.0,
            val packets: Long = 0
        )

        @Volatile
        var state = State()
            private set

        @Volatile
        private var instance: ControlReceiver? = null

        /** 幂等启动：进程内只保留一个接收线程。 */
        fun startIfNeeded(): ControlReceiver {
            instance?.let { if (it.active) return it }
            val receiver = ControlReceiver()
            instance = receiver
            receiver.start()
            return receiver
        }

        fun stop() {
            instance?.stopInternal()
            instance = null
            state = State(listening = false, status = "已停止")
        }
    }

    @Volatile
    private var active = false
    private var socket: DatagramSocket? = null
    private var worker: Thread? = null
    private val latest = AtomicReference<ControlProtocol.Event?>(null)

    /** 供后续映射/注入模块取用：永远是最新一条。 */
    fun latestEvent(): ControlProtocol.Event? = latest.get()

    private fun start() {
        if (active) return
        active = true
        state = state.copy(status = "正在绑定 UDP ${ControlProtocol.PORT}…")
        worker = thread(name = "coresight-control-rx") {
            receiveLoop()
        }
    }

    private fun receiveLoop() {
        val udp = try {
            DatagramSocket(null).apply {
                reuseAddress = true
                bind(InetSocketAddress("0.0.0.0", ControlProtocol.PORT))
            }
        } catch (e: SocketException) {
            Log.e(TAG, "控制端口 ${ControlProtocol.PORT} 绑定失败", e)
            state = State(listening = false, status = "端口 ${ControlProtocol.PORT} 被占用")
            active = false
            return
        }
        socket = udp
        state = State(listening = true, status = "监听中 UDP :${ControlProtocol.PORT}")
        Log.i(TAG, "控制通道开始监听 UDP ${ControlProtocol.PORT}")

        val buffer = ByteArray(64)
        val packet = DatagramPacket(buffer, buffer.size)
        var windowStartNs = System.nanoTime()
        var windowCount = 0
        var fps = 0.0
        var total = 0L
        var peer = "-"
        var lastEvent: ControlProtocol.Event? = null

        while (active) {
            try {
                udp.receive(packet)
            } catch (e: Exception) {
                if (!active) break
                Log.w(TAG, "控制接收异常: ${e.message}")
                continue
            }

            val event = ControlProtocol.decode(packet.data, packet.length) ?: continue
            latest.set(event)
            lastEvent = event
            peer = packet.address?.hostAddress ?: "-"
            total += 1
            windowCount += 1

            val now = System.nanoTime()
            if (now - windowStartNs >= 1_000_000_000L) {
                fps = windowCount * 1_000_000_000.0 / (now - windowStartNs)
                windowCount = 0
                windowStartNs = now
            }

            state = State(
                listening = true,
                status = "监听中 UDP :${ControlProtocol.PORT}",
                peer = peer,
                lastEvent = lastEvent,
                recvFps = fps,
                packets = total
            )

            // 事件量小，保留日志便于验收；正式接注入后可降级为 VERBOSE。
            Log.d(TAG, "控制事件 #${event.seq} ${event.summary()} from $peer")
        }

        runCatching { udp.close() }
        socket = null
        if (!active) {
            state = state.copy(listening = false, status = "已停止")
        }
    }

    private fun stopInternal() {
        active = false
        runCatching { socket?.close() }
        socket = null
        worker?.interrupt()
        worker = null
        latest.set(null)
    }
}
