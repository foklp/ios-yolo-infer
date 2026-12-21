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
    const val USE_IOS_INFER = false
    const val DEFAULT_HOST = "172.20.10.1"
    const val DEFAULT_PORT = 9000
    const val INPUT_SIZE = IosProtocol.INPUT_SIZE
    const val JPEG_QUALITY = 80
    const val CONNECT_TIMEOUT_MS = 1500
    const val READ_TIMEOUT_MS = 3000
    /** 实时模式读超时：丢当前帧，不重试、不排队。 */
    const val LIVE_READ_TIMEOUT_MS = 1000
    const val MAX_RETRY = 1
    const val TAG = "CoreSight"
}

data class IosEchoResult(val seq: Int, val rttMs: Long, val inferMs: Int)

data class IosInferResult(
    val seq: Int,
    val inferMs: Int,
    val rttMs: Long,
    val detections: List<IosProtocol.Detection>,
    /** Native 裁剪/格式转换 + JPEG 编码耗时（服务层可继续累加）。 */
    val encodeMs: Double = 0.0,
    /** 实际 socket 写入与 flush 耗时。 */
    val sendMs: Double = 0.0,
    /** flush 完成到完整回包收齐，包含网络、iOS 解码与推理。 */
    val waitMs: Double = 0.0,
    val payloadBytes: Int = 0,
    val format: Int = IosProtocol.FMT_JPEG
)

/** 阻塞式 TCP 客户端；每次请求最多一个未完成回包。所有网络方法必须在后台线程调用。 */
class IosInferClient(
    @Volatile var host: String = IosInferConfig.DEFAULT_HOST,
    @Volatile var port: Int = IosInferConfig.DEFAULT_PORT
) {
    @Volatile var lastError: String? = null
        private set

    /** 在长度前缀、25B 头和 payload 全部 flush 后回调。 */
    @Volatile var onRequestSent: (() -> Unit)? = null

    private val lock = Any()
    private val seqGen = AtomicInteger(0)
    private var socket: Socket? = null
    private var input: DataInputStream? = null
    private var output: DataOutputStream? = null

    private class ReusableJpegStream(initialSize: Int) : ByteArrayOutputStream(initialSize) {
        val bytes: ByteArray get() = buf
        val length: Int get() = count
    }

    // 只在同一线程连续推理时复用；不复位内部数组，避免每帧重新增长/分配。
    private val jpegStream = ReusableJpegStream(64 * 1024)

    private data class RoundTrip(
        val seq: Int,
        val inferMs: Int,
        val rttMs: Long,
        val sendMs: Double,
        val waitMs: Double,
        val detections: List<IosProtocol.Detection>
    )

    fun isConnected(): Boolean = synchronized(lock) { connectedLocked() }

    private fun connectedLocked(): Boolean {
        val s = socket ?: return false
        return s.isConnected && !s.isClosed && input != null && output != null
    }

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

    fun echo(): IosEchoResult? {
        var attempt = 0
        while (true) {
            val result = synchronized(lock) {
                if (!ensureConnectedLocked()) return null
                val payload = IosProtocol.encodeEchoPayload()
                try {
                    val trip = roundTripLocked(IosProtocol.FMT_ECHO, payload, payload.size)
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

    fun infer(
        roiBitmap: Bitmap,
        readTimeoutMs: Int = IosInferConfig.READ_TIMEOUT_MS,
        maxRetries: Int = IosInferConfig.MAX_RETRY
    ): IosInferResult? = inferJpeg(roiBitmap, IosInferConfig.JPEG_QUALITY, readTimeoutMs, maxRetries)

    fun inferJpeg(
        roiBitmap: Bitmap,
        quality: Int,
        readTimeoutMs: Int,
        maxRetries: Int
    ): IosInferResult? {
        val startNs = System.nanoTime()
        jpegStream.reset()
        val ok = roiBitmap.compress(Bitmap.CompressFormat.JPEG, quality, jpegStream)
        val encodeMs = (System.nanoTime() - startNs) / 1_000_000.0
        if (!ok) {
            lastError = "JPEG 编码失败"
            return null
        }
        return inferPayload(
            format = IosProtocol.FMT_JPEG,
            payload = jpegStream.bytes,
            payloadLength = jpegStream.length,
            readTimeoutMs = readTimeoutMs,
            maxRetries = maxRetries,
            encodeMs = encodeMs
        )
    }

    /** 直接发送复用数组里的 raw RGB 载荷，socket 写出前不复制到整包数组。 */
    fun inferRaw(
        format: Int,
        payload: ByteArray,
        payloadLength: Int = payload.size,
        readTimeoutMs: Int,
        maxRetries: Int
    ): IosInferResult? = inferPayload(
        format, payload, payloadLength, readTimeoutMs, maxRetries, encodeMs = 0.0
    )

    private fun inferPayload(
        format: Int,
        payload: ByteArray,
        payloadLength: Int,
        readTimeoutMs: Int,
        maxRetries: Int,
        encodeMs: Double
    ): IosInferResult? {
        var attempt = 0
        while (true) {
            val result = synchronized(lock) {
                if (!ensureConnectedLocked(readTimeoutMs)) return null
                try {
                    val trip = roundTripLocked(format, payload, payloadLength)
                    IosInferResult(
                        seq = trip.seq,
                        inferMs = trip.inferMs,
                        rttMs = trip.rttMs,
                        detections = trip.detections,
                        encodeMs = encodeMs,
                        sendMs = trip.sendMs,
                        waitMs = trip.waitMs,
                        payloadBytes = payloadLength,
                        format = format
                    )
                } catch (e: IOException) {
                    lastError = "推理请求失败: ${e.message ?: e.javaClass.simpleName}"
                    Log.w(IosInferConfig.TAG, lastError!!)
                    closeLocked()
                    null
                }
            }
            if (result != null) return result
            if (++attempt > maxRetries) return null
        }
    }

    private fun ensureConnectedLocked(
        readTimeoutMs: Int = IosInferConfig.READ_TIMEOUT_MS
    ): Boolean {
        if (connectedLocked()) {
            runCatching { socket?.soTimeout = readTimeoutMs }
            return true
        }
        closeLocked()
        if (port !in 1..65535) {
            lastError = "端口非法: $port"
            return false
        }
        return try {
            val s = Socket()
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(host, port), IosInferConfig.CONNECT_TIMEOUT_MS)
            s.soTimeout = readTimeoutMs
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

    private fun roundTripLocked(fmt: Int, payload: ByteArray, payloadLength: Int): RoundTrip {
        val out = output ?: throw IOException("socket 未连接")
        val inp = input ?: throw IOException("socket 未连接")
        if (payloadLength < 0 || payloadLength > payload.size) throw IOException("payload 长度非法")

        val seq = seqGen.incrementAndGet()
        val tsMs = System.currentTimeMillis()
        val header = IosProtocol.encodeRequestHeader(
            seq, tsMs, IosProtocol.INPUT_SIZE, IosProtocol.INPUT_SIZE, fmt, payloadLength
        )

        val writeStartNs = System.nanoTime()
        out.writeInt(IosProtocol.REQ_HEADER_SIZE + payloadLength)
        out.write(header)
        out.write(payload, 0, payloadLength)
        out.flush()
        val sentNs = System.nanoTime()
        onRequestSent?.invoke()

        val respLen = inp.readInt()
        if (respLen <= 0 || respLen > IosProtocol.MAX_PAYLOAD) {
            throw IOException("非法响应长度: $respLen")
        }
        val respBody = ByteArray(respLen)
        inp.readFully(respBody)
        val receivedNs = System.nanoTime()

        val response = try {
            IosProtocol.decodeResponse(respBody)
        } catch (e: IllegalArgumentException) {
            throw IOException(e.message ?: "响应解析失败", e)
        }
        if (response.seq != seq) throw IOException("seq 不匹配: 期望 $seq，收到 ${response.seq}")
        if (response.tsMs != tsMs) throw IOException("ts_ms 不匹配")

        return RoundTrip(
            seq = response.seq,
            inferMs = response.inferMs,
            rttMs = (receivedNs - writeStartNs) / 1_000_000L,
            sendMs = (sentNs - writeStartNs) / 1_000_000.0,
            waitMs = (receivedNs - sentNs) / 1_000_000.0,
            detections = response.detections
        )
    }
}

/** 静态选图路径仍保留；实时采集直接 Native 裁 320，不经过这个整图缩放路径。 */
fun cropRoiTo320(source: Bitmap, roi: Roi, size: Int = IosProtocol.INPUT_SIZE): Bitmap {
    val crop = Bitmap.createBitmap(source, roi.left, roi.top, roi.width, roi.height)
    if (crop.width == size && crop.height == size) return crop
    val scaled = Bitmap.createScaledBitmap(crop, size, size, true)
    if (scaled !== crop) crop.recycle()
    return scaled
}
