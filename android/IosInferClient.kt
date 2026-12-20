package com.example.yolo.infer

import android.graphics.Bitmap
import android.util.Log
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.EOFException
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicInteger

/**
 * 安卓端 iOS 推理客户端（TCP 9000 + 4 字节大端长度前缀）。
 *
 * 用法（必须在后台线程调用，不能放主线程）：
 *
 *   // 1. 开关
 *   if (IosInferConfig.USE_IOS_INFER) {
 *       val roi = Roi(left = cropLeft, top = cropTop, width = 320, height = 320)
 *       val crop = Bitmap.createBitmap(frameBitmap, roi.left, roi.top, roi.width, roi.height)
 *       val result = iosClient.infer(crop)          // 阻塞，返回 null 表示失败
 *       if (result != null) {
 *           drawDetections(canvas, result.detections, roi)   // 映射回屏幕
 *           tvRtt.text = "RTT ${result.rttMs}ms / infer ${result.inferMs}ms"
 *       } else if (IosInferConfig.FALLBACK_TO_LOCAL) {
 *           localDetector.detect(frameBitmap)               // 回退本机推理
 *       }
 *   }
 *
 * 协议：请求 "YOLO" + seq(u32) + ts_ms(u64) + w(u16) + h(u16) + fmt(u8) + len(u32) + payload
 *      响应 "RESP" + seq(u32) + ts_ms(u64) + infer_ms(u32) + count(u16) + count * (6 * f32)
 */
object IosInferConfig {
    /** 总开关：true = 走 iPhone 推理，false = 走原来的本机推理 */
    const val USE_IOS_INFER = false

    /** 热点网关。手机自己也常是 172.20.10.2，按面板显示的实际 IP 填 */
    const val HOST = "172.20.10.1"
    const val PORT = 9000

    /** 模型固定 320 输入，不要改 */
    const val INPUT_SIZE = 320
    const val JPEG_QUALITY = 80

    const val CONNECT_TIMEOUT_MS = 1500
    const val READ_TIMEOUT_MS = 2500

    /** iPhone 掉线时是否自动回退本机推理 */
    const val FALLBACK_TO_LOCAL = true

    /** 每帧重连次数上限，避免坏网下疯狂重连 */
    const val MAX_RETRY = 1

    const val TAG = "IosInfer"
}

/** ROI 在屏幕/相机坐标系里的位置，用于把 320 空间的框映射回去 */
data class Roi(val left: Int, val top: Int, val width: Int, val height: Int) {
    fun mapX(x: Float): Float = left + x * width / IosInferConfig.INPUT_SIZE
    fun mapY(y: Float): Float = top + y * height / IosInferConfig.INPUT_SIZE
}

data class IosDetection(
    val x1: Float,
    val y1: Float,
    val x2: Float,
    val y2: Float,
    val score: Float,
    val classId: Int
)

data class IosInferResult(
    val seq: Int,
    val inferMs: Int,
    /** 客户端测的往返时间，含网络 + iPhone 推理 */
    val rttMs: Long,
    val detections: List<IosDetection>
)

class IosInferClient(
    private val host: String = IosInferConfig.HOST,
    private val port: Int = IosInferConfig.PORT
) {
    private var socket: Socket? = null
    private var input: DataInputStream? = null
    private var output: DataOutputStream? = null
    private val seqGen = AtomicInteger(0)
    private val lock = Any()

    @Volatile
    var lastError: String? = null
        private set

    fun isConnected(): Boolean = socket?.isConnected == true && socket?.isClosed == false

    @Synchronized
    fun connect(): Boolean {
        close()
        return try {
            val s = Socket()
            s.tcpNoDelay = true
            s.connect(InetSocketAddress(host, port), IosInferConfig.CONNECT_TIMEOUT_MS)
            s.soTimeout = IosInferConfig.READ_TIMEOUT_MS
            socket = s
            input = DataInputStream(BufferedInputStream(s.getInputStream()))
            output = DataOutputStream(BufferedOutputStream(s.getOutputStream()))
            lastError = null
            Log.i(IosInferConfig.TAG, "连接 $host:$port 成功")
            true
        } catch (e: IOException) {
            lastError = "连接失败: ${e.message}"
            Log.w(IosInferConfig.TAG, lastError!!)
            close()
            false
        }
    }

    @Synchronized
    fun close() {
        runCatching { input?.close() }
        runCatching { output?.close() }
        runCatching { socket?.close() }
        input = null
        output = null
        socket = null
    }

    /**
     * 发送 320x320 ROI，返回检测结果（坐标在 320 空间）。
     * 阻塞调用，务必在 IO 线程执行。
     */
    fun infer(roiBitmap: Bitmap): IosInferResult? {
        var attempt = 0
        while (attempt <= IosInferConfig.MAX_RETRY) {
            if (!isConnected() && !connect()) {
                attempt++
                continue
            }
            try {
                return synchronized(lock) { roundTrip(roiBitmap) }
            } catch (e: IOException) {
                lastError = "传输失败: ${e.message}"
                Log.w(IosInferConfig.TAG, lastError!!)
                close()
                attempt++
            }
        }
        return null
    }

    /** Echo：不发图，只验证连通性与 RTT */
    fun echo(): IosInferResult? {
        if (!isConnected() && !connect()) return null
        return try {
            synchronized(lock) { roundTrip(null) }
        } catch (e: IOException) {
            lastError = "Echo 失败: ${e.message}"
            close()
            null
        }
    }

    private fun roundTrip(roiBitmap: Bitmap?): IosInferResult {
        val out = output ?: throw IOException("socket 未连接")
        val inp = input ?: throw IOException("socket 未连接")

        val payload: ByteArray
        val fmt: Int
        if (roiBitmap == null) {
            payload = ByteArray(0)
            fmt = FMT_ECHO
        } else {
            val scaled = if (roiBitmap.width != IosInferConfig.INPUT_SIZE ||
                roiBitmap.height != IosInferConfig.INPUT_SIZE
            ) {
                Bitmap.createScaledBitmap(
                    roiBitmap,
                    IosInferConfig.INPUT_SIZE,
                    IosInferConfig.INPUT_SIZE,
                    true
                )
            } else {
                roiBitmap
            }
            payload = compressJpeg(scaled)
            fmt = FMT_JPEG
        }

        val seq = seqGen.incrementAndGet()
        val tsMs = System.currentTimeMillis()
        val startNs = System.nanoTime()

        // ---- 请求体（小端）----
        val body = ByteBuffer.allocate(REQ_HEADER + payload.size).order(ByteOrder.LITTLE_ENDIAN)
        body.put(REQ_MAGIC)
        body.putInt(seq)
        body.putLong(tsMs)
        body.putShort(IosInferConfig.INPUT_SIZE.toShort())
        body.putShort(IosInferConfig.INPUT_SIZE.toShort())
        body.put(fmt.toByte())
        body.putInt(payload.size)
        body.put(payload)

        // ---- 4 字节大端长度前缀 ----
        out.writeInt(body.capacity())
        out.write(body.array())
        out.flush()

        // ---- 读响应 ----
        val length = inp.readInt() // 大端
        if (length <= 0 || length > MAX_PAYLOAD) throw IOException("非法帧长度 $length")
        val resp = ByteArray(length)
        inp.readFully(resp)

        val rttMs = (System.nanoTime() - startNs) / 1_000_000

        val buf = ByteBuffer.wrap(resp).order(ByteOrder.LITTLE_ENDIAN)
        val magic = ByteArray(4).also { buf.get(it) }
        if (!magic.contentEquals(RESP_MAGIC)) throw IOException("响应 magic 错误")

        val rSeq = buf.int
        buf.long // 回填的 ts_ms，服务端时钟无关，客户端自己算 RTT
        val inferMs = buf.int
        val count = buf.short.toInt() and 0xFFFF

        if (count < 0 || resp.size < RESP_HEADER + count * DET_SIZE) {
            throw IOException("响应长度与 count 不符")
        }

        val dets = ArrayList<IosDetection>(count)
        repeat(count) {
            dets.add(
                IosDetection(
                    x1 = buf.float,
                    y1 = buf.float,
                    x2 = buf.float,
                    y2 = buf.float,
                    score = buf.float,
                    classId = buf.float.toInt()
                )
            )
        }

        if (rSeq != seq) Log.w(IosInferConfig.TAG, "seq 不匹配 期望 $seq 收到 $rSeq")
        return IosInferResult(seq = seq, inferMs = inferMs, rttMs = rttMs, detections = dets)
    }

    private fun compressJpeg(bitmap: Bitmap): ByteArray {
        val bos = ByteArrayOutputStream(64 * 1024)
        bitmap.compress(Bitmap.CompressFormat.JPEG, IosInferConfig.JPEG_QUALITY, bos)
        return bos.toByteArray()
    }

    companion object {
        private val REQ_MAGIC = byteArrayOf(0x59, 0x4F, 0x4C, 0x4F) // "YOLO"
        private val RESP_MAGIC = byteArrayOf(0x52, 0x45, 0x53, 0x50) // "RESP"
        private const val REQ_HEADER = 25
        private const val RESP_HEADER = 22
        private const val DET_SIZE = 24
        private const val MAX_PAYLOAD = 8 * 1024 * 1024
        private const val FMT_JPEG = 1
        private const val FMT_ECHO = 3
    }
}

/** 把 320 空间的检测框映射回屏幕坐标，供 Canvas / Compose 画框 */
fun IosDetection.toScreenRect(roi: Roi): FloatArray =
    floatArrayOf(roi.mapX(x1), roi.mapY(y1), roi.mapX(x2), roi.mapY(y2))

/**
 * 从相机帧里裁 320x320 ROI。
 * letterbox=false 时直接拉伸（与训练/安卓端一致的“硬裁”），
 * 需要保持比例就自己算 padding 并把 Roi 记录下来。
 */
fun cropSquareRoi(frame: Bitmap, centerX: Int, centerY: Int, size: Int = IosInferConfig.INPUT_SIZE): Pair<Bitmap, Roi> {
    val half = size / 2
    var left = centerX - half
    var top = centerY - half
    left = left.coerceIn(0, maxOf(0, frame.width - size))
    top = top.coerceIn(0, maxOf(0, frame.height - size))
    val w = minOf(size, frame.width - left)
    val h = minOf(size, frame.height - top)
    val crop = Bitmap.createBitmap(frame, left, top, w, h)
    val scaled = if (w != size || h != size) Bitmap.createScaledBitmap(crop, size, size, true) else crop
    return scaled to Roi(left, top, w, h)
}
