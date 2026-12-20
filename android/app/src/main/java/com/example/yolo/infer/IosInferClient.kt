package com.example.yolo.infer

import android.graphics.Bitmap
import android.util.Log
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.atomic.AtomicInteger

object IosInferConfig {
    /** 开关默认值：默认关闭，界面 Switch 可在运行时切换并持久化 */
    const val USE_IOS_INFER = false

    const val DEFAULT_HOST = "172.20.10.1"
    const val DEFAULT_PORT = 9000

    const val INPUT_SIZE = IosProtocol.INPUT_SIZE
    const val JPEG_QUALITY = 80

    const val CONNECT_TIMEOUT_MS = 1500
    const val READ_TIMEOUT_MS = 3000

    /** 断线后重试次数 */
    const val MAX_RETRY = 1

    const val TAG = "IosInfer"
}

data class IosEchoResult(
    val seq: Int,
    val rttMs: Long,
    val inferMs: Int
)

data class IosInferResult(
    val seq: Int,
    /** iOS 端纯推理耗时（毫秒） */
    val inferMs: Int,
    /** 客户端测的完整往返时间（毫秒） */
    val rttMs: Long,
    val detections: List<IosProtocol.Detection>
)

/**
 * 连接 iOS 推理端（TCP 9000）。
 *
 * - [echo]：发 1KB 测试包（fmt=3），服务端按协议回 RESP 并原样回填 seq/ts，客户端校验后算 RTT
 * - [infer]：把 320x320 ROI 压成 JPEG(80) 按协议发送，解析 320 空间的检测框
 *
 * 所有网络方法都会阻塞，必须在后台线程调用。
 */
class IosInferClient(
    @Volatile var host: String = IosInferConfig.DEFAULT_HOST,
    @Volatile var port: Int = IosInferConfig.DEFAULT_PORT
) {
    @Volatile
    var lastError: String? = null
        private set

    private val lock = Any()
    private val seqGen = AtomicInteger(0)
    private var socket: Socket? = null
    private var input: DataInputStream? = null
    private var output: DataOutputStream? = null

    private data class RoundTrip(
        val seq: Int,
        val inferMs: Int,
        val rttMs: Long,
        val detections: List<IosProtocol.Detection>
    )

    fun isConnected(): Boolean = synchronized(lock) { connectedLocked() }

    private fun connectedLocked(): Boolean {
        val s = socket ?: return false
        return s.isConnected && !s.isClosed && input != null && output != null
    }

    /** 修改目标地址；地址变化时断开旧连接。 */
    fun updateEndpoint(newHost: String, newPort: Int) = synchronized(lock) {
        val h = newHost.trim()
        if (h != host || newPort != port) {
            closeLocked()
            host = h
            port = newPort
        }
    }

    fun close() = synchronized(lock) { closeLocked() }

    private fun closeLocked() {
        runCatching { input?.close() }
        runCatching { output?.close() }
        runCatching { socket?.close() }
        input = null
        output = null
        socket = null
    }

    /**
     * Echo 测试：发 1KB 测试包（fmt=3）→ 收 RESP → 校验 seq/ts → 返回 RTT。
     * 与已构建的 iOS IPA 兼容（服务端不推理，infer_ms=0，count=0）。
     */
    fun echo(): IosEchoResult? {
        var attempt = 0
        while (true) {
            val result = synchronized(lock) {
                if (!ensureConnectedLocked()) return null
                try {
                    val trip = roundTripLocked(IosProtocol.FMT_ECHO, IosProtocol.encodeEchoPayload())
                    IosEchoResult(seq = trip.seq, rttMs = trip.rttMs, inferMs = trip.inferMs)
                } catch (e: IOException) {
                    lastError = "Echo 失败: ${e.message ?: e.javaClass.simpleName}"
                    Log.w(IosInferConfig.TAG, lastError!!)
                    closeLocked()
                    null
                }
            }
            if (result != null) return result
            if (++attempt > IosInferConfig.MAX_RETRY) return null
        }
    }

    /**
     * 推理：发送 320x320 ROI（JPEG 80），返回 320 空间的检测框与耗时。
     */
    fun infer(roiBitmap: Bitmap): IosInferResult? {
        val payload = compressJpeg(roiBitmap)
        if (payload == null) {
            lastError = "JPEG 编码失败"
            return null
        }
        var attempt = 0
        while (true) {
            val result = synchronized(lock) {
                if (!ensureConnectedLocked()) return null
                try {
                    val trip = roundTripLocked(IosProtocol.FMT_JPEG, payload)
                    IosInferResult(
                        seq = trip.seq,
                        inferMs = trip.inferMs,
                        rttMs = trip.rttMs,
                        detections = trip.detections
                    )
                } catch (e: IOException) {
                    lastError = "推理请求失败: ${e.message ?: e.javaClass.simpleName}"
                    Log.w(IosInferConfig.TAG, lastError!!)
                    closeLocked()
                    null
                }
            }
            if (result != null) return result
            if (++attempt > IosInferConfig.MAX_RETRY) return null
        }
    }

    private fun ensureConnectedLocked(): Boolean {
        if (connectedLocked()) return true
        closeLocked()
        if (port !in 1..65535) {
            lastError = "端口非法: $port"
            return false
        }
        return try {
            val s = Socket()
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(host, port), IosInferConfig.CONNECT_TIMEOUT_MS)
            s.soTimeout = IosInferConfig.READ_TIMEOUT_MS
            socket = s
            input = DataInputStream(BufferedInputStream(s.getInputStream()))
            output = DataOutputStream(BufferedOutputStream(s.getOutputStream()))
            lastError = null
            Log.i(IosInferConfig.TAG, "已连接 $host:$port")
            true
        } catch (e: IOException) {
            lastError = "连接 $host:$port 失败: ${e.message ?: e.javaClass.simpleName}"
            Log.w(IosInferConfig.TAG, lastError!!)
            closeLocked()
            false
        }
    }

    private fun roundTripLocked(fmt: Int, payload: ByteArray): RoundTrip {
        val out = output ?: throw IOException("socket 未连接")
        val inp = input ?: throw IOException("socket 未连接")

        val seq = seqGen.incrementAndGet()
        val tsMs = System.currentTimeMillis()
        val body = IosProtocol.encodeRequest(
            seq = seq,
            tsMs = tsMs,
            width = IosProtocol.INPUT_SIZE,
            height = IosProtocol.INPUT_SIZE,
            fmt = fmt,
            payload = payload
        )

        val startNs = System.nanoTime()

        // 4 字节大端长度前缀（DataOutputStream.writeInt 即大端）
        out.writeInt(body.size)
        out.write(body)
        out.flush()

        val respLen = inp.readInt()
        if (respLen <= 0 || respLen > IosProtocol.MAX_PAYLOAD) {
            throw IOException("非法响应长度: $respLen")
        }
        val respBody = ByteArray(respLen)
        inp.readFully(respBody)
        val rttMs = (System.nanoTime() - startNs) / 1_000_000L

        val response = try {
            IosProtocol.decodeResponse(respBody)
        } catch (e: IllegalArgumentException) {
            throw IOException(e.message ?: "响应解析失败", e)
        }
        if (response.seq != seq) {
            throw IOException("seq 不匹配: 期望 $seq，收到 ${response.seq}")
        }
        if (response.tsMs != tsMs) {
            throw IOException("ts_ms 不匹配: 期望 $tsMs，收到 ${response.tsMs}")
        }
        return RoundTrip(
            seq = response.seq,
            inferMs = response.inferMs,
            rttMs = rttMs,
            detections = response.detections
        )
    }

    private fun compressJpeg(bitmap: Bitmap): ByteArray? {
        val bos = ByteArrayOutputStream(64 * 1024)
        val ok = bitmap.compress(Bitmap.CompressFormat.JPEG, IosInferConfig.JPEG_QUALITY, bos)
        return if (ok) bos.toByteArray() else null
    }
}

/** 按 ROI 从源图裁出并缩放到 320x320，用于发送。调用方负责 recycle 返回值。 */
fun cropRoiTo320(
    source: Bitmap,
    roi: Roi,
    size: Int = IosProtocol.INPUT_SIZE
): Bitmap {
    val crop = Bitmap.createBitmap(source, roi.left, roi.top, roi.width, roi.height)
    if (crop.width == size && crop.height == size) return crop
    val scaled = Bitmap.createScaledBitmap(crop, size, size, true)
    if (scaled !== crop) crop.recycle()
    return scaled
}
