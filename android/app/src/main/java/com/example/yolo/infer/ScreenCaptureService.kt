package com.example.yolo.infer

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.PixelFormat
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.Image
import android.media.ImageReader
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.provider.Settings
import android.util.DisplayMetrics
import android.util.Log
import android.view.Gravity
import android.view.WindowManager
import java.nio.ByteBuffer
import java.util.concurrent.atomic.AtomicLong
import kotlin.concurrent.thread

/** 每个已收包帧的单调时钟/墙上时钟；画框完成后据此计算真实 e2e。 */
internal data class FrameTiming(
    val frameId: Long,
    val capturedAtNs: Long,
    val capturedAtMs: Long,
    val sentAtNs: Long,
    val sentAtMs: Long,
    val receivedAtNs: Long,
    val receivedAtMs: Long
)

data class LiveSnapshot(
    val running: Boolean = false,
    val captureFps: Double = 0.0,
    val sendFps: Double = 0.0,
    val broadcastFps: Double = 0.0,
    val captureFrames: Long = 0,
    val sentFrames: Long = 0,
    val broadcastPackets: Long = 0,
    val receivedFrames: Long = 0,
    val droppedFrames: Long = 0,
    val rttMs: Long? = null,
    val inferMs: Int? = null,
    val encodeMs: Double = 0.0,
    val sendMs: Double = 0.0,
    val waitMs: Double = 0.0,
    val e2eMs: Double? = null,
    val captureTimestampMs: Long = 0,
    val sendTimestampMs: Long = 0,
    val receiveTimestampMs: Long = 0,
    val drawTimestampMs: Long = 0,
    val boxes: Int = 0,
    val staleResponses: Long = 0,
    val payloadMode: String = "-",
    val benchmarkSummary: String = "",
    val broadcastEnabled: Boolean = false,
    val status: String = "未启动"
)

private class RealtimeStats {
    val captured = AtomicLong()
    val sent = AtomicLong()
    val received = AtomicLong()
    val dropped = AtomicLong()
    val stale = AtomicLong()
    val broadcastSent = AtomicLong()

    @Volatile var rttMs: Long? = null
    @Volatile var inferMs: Int? = null
    @Volatile var encodeMs = 0.0
    @Volatile var sendMs = 0.0
    @Volatile var waitMs = 0.0
    @Volatile var e2eMs: Double? = null
    @Volatile var captureTimestampMs = 0L
    @Volatile var sendTimestampMs = 0L
    @Volatile var receiveTimestampMs = 0L
    @Volatile var drawTimestampMs = 0L
    @Volatile var boxes = 0
    @Volatile var payloadMode = "-"
    @Volatile var benchmarkSummary = ""
    @Volatile var broadcastEnabled = false
    @Volatile var status = "初始化"

    private var windowStartNs = System.nanoTime()
    private var lastCaptured = 0L
    private var lastSent = 0L
    private var lastBroadcastSent = 0L
    private var captureFps = 0.0
    private var sendFps = 0.0
    private var broadcastFps = 0.0

    fun onReceived(timing: FrameTiming, result: IosInferResult, mode: PayloadMode) {
        rttMs = result.rttMs
        inferMs = result.inferMs
        encodeMs = result.encodeMs
        sendMs = result.sendMs
        waitMs = result.waitMs
        captureTimestampMs = timing.capturedAtMs
        sendTimestampMs = timing.sentAtMs
        receiveTimestampMs = timing.receivedAtMs
        payloadMode = mode.label
    }

    fun onDrawn(timing: FrameTiming, drawnAtNs: Long) {
        drawTimestampMs = System.currentTimeMillis()
        e2eMs = (drawnAtNs - timing.capturedAtNs) / 1_000_000.0
    }

    @Synchronized
    fun snapshot(running: Boolean): LiveSnapshot {
        val now = System.nanoTime()
        val captureTotal = captured.get()
        val sendTotal = sent.get()
        val broadcastTotal = broadcastSent.get()
        val elapsedNs = now - windowStartNs
        if (elapsedNs >= 1_000_000_000L) {
            captureFps = (captureTotal - lastCaptured) * 1_000_000_000.0 / elapsedNs
            sendFps = (sendTotal - lastSent) * 1_000_000_000.0 / elapsedNs
            broadcastFps = (broadcastTotal - lastBroadcastSent) * 1_000_000_000.0 / elapsedNs
            windowStartNs = now
            lastCaptured = captureTotal
            lastSent = sendTotal
            lastBroadcastSent = broadcastTotal
        }
        return LiveSnapshot(
            running = running,
            captureFps = if (running) captureFps else 0.0,
            sendFps = if (running) sendFps else 0.0,
            broadcastFps = if (running && broadcastEnabled) broadcastFps else 0.0,
            captureFrames = captureTotal,
            sentFrames = sendTotal,
            broadcastPackets = broadcastTotal,
            receivedFrames = received.get(),
            droppedFrames = dropped.get(),
            rttMs = rttMs,
            inferMs = inferMs,
            encodeMs = encodeMs,
            sendMs = sendMs,
            waitMs = waitMs,
            e2eMs = e2eMs,
            captureTimestampMs = captureTimestampMs,
            sendTimestampMs = sendTimestampMs,
            receiveTimestampMs = receiveTimestampMs,
            drawTimestampMs = drawTimestampMs,
            boxes = boxes,
            staleResponses = stale.get(),
            payloadMode = payloadMode,
            benchmarkSummary = benchmarkSummary,
            broadcastEnabled = broadcastEnabled,
            status = status
        )
    }
}

/**
 * 采集与发送完全解耦：2 个 FrameBuffer 循环复用，slot 只有最新帧，网络串行且不排队。
 * raw RGB 由 Native 按 rowStride 直接生成；JPEG 只多一次 320 Bitmap 拷贝与编码。
 */
class ScreenCaptureService : Service() {

    companion object {
        const val ACTION_START = "com.example.yolo.infer.action.START_CAPTURE"
        const val ACTION_STOP = "com.example.yolo.infer.action.STOP_CAPTURE"
        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"
        const val EXTRA_HOST = "host"
        const val EXTRA_PORT = "port"
        const val EXTRA_LATEST_ONLY = "latest_only"
        const val EXTRA_PAYLOAD_SELECTION = "payload_selection"
        const val EXTRA_UDP_BROADCAST = "udp_broadcast"
        const val EXTRA_SHOW_ROI = "show_roi_overlay"
        const val EXTRA_HIDE_OVERLAYS = "hide_overlays"

        private const val TAG = "CoreSight"
        private const val CHANNEL_ID = "screen_capture"
        private const val NOTIFICATION_ID = 41
        private const val SIDE = IosProtocol.INPUT_SIZE

        @Volatile var latestSnapshot = LiveSnapshot()
            private set
        @Volatile private var runningInstance: ScreenCaptureService? = null

        fun setLatestOnly(enabled: Boolean) {
            runningInstance?.latestOnly = enabled
        }

        /** 0=AUTO，1..4=PayloadMode。 */
        fun setPayloadSelection(selection: Int) {
            runningInstance?.applyPayloadSelection(selection)
        }

        fun setUdpBroadcast(enabled: Boolean) {
            runningInstance?.applyUdpBroadcast(enabled)
        }

        fun setShowRoiOverlay(enabled: Boolean) {
            runningInstance?.applyShowRoiOverlay(enabled)
        }

        fun setHideOverlays(hidden: Boolean) {
            runningInstance?.applyHideOverlays(hidden)
        }
    }

    /** 所有数组和 Bitmap 长期复用；只有当前 id/时间戳会变化。 */
    private inner class FrameBuffer {
        val rgba = ByteArray(SIDE * SIDE * 4)
        val rgbaView: ByteBuffer = ByteBuffer.wrap(rgba)
        val rgb888 = ByteArray(SIDE * SIDE * 3)
        val rgb565 = ByteArray(SIDE * SIDE * 2)
        val bitmap: Bitmap = Bitmap.createBitmap(SIDE, SIDE, Bitmap.Config.ARGB_8888)

        var id = 0L
        var mode = PayloadMode.JPEG80
        var capturedAtNs = 0L
        var capturedAtMs = 0L
        var sentAtNs = 0L
        var sentAtMs = 0L
        var cropMs = 0.0
        var captureWidth = 0
        var captureHeight = 0

        fun reset(newId: Long, newMode: PayloadMode, newCaptureWidth: Int, newCaptureHeight: Int) {
            id = newId
            mode = newMode
            captureWidth = newCaptureWidth
            captureHeight = newCaptureHeight
            capturedAtNs = System.nanoTime()
            capturedAtMs = System.currentTimeMillis()
            sentAtNs = 0L
            sentAtMs = 0L
            cropMs = 0.0
        }

        fun timing(receivedAtNs: Long) = FrameTiming(
            frameId = id,
            capturedAtNs = capturedAtNs,
            capturedAtMs = capturedAtMs,
            sentAtNs = sentAtNs,
            sentAtMs = sentAtMs,
            receivedAtNs = receivedAtNs,
            receivedAtMs = System.currentTimeMillis()
        )
    }

    private val slot = LatestValueSlot<FrameBuffer>()
    private val freeBuffers = ArrayDeque<FrameBuffer>()
    private val poolLock = Object()
    private val benchmark = PayloadBenchmark(samplesPerMode = 6)
    private val frameIdGen = AtomicLong()
    private val latestSentFrameId = AtomicLong()
    private val uiHandler = Handler(Looper.getMainLooper())
    private val stats = RealtimeStats()
    private val broadcastLock = Object()
    private val windowManager by lazy { getSystemService(WINDOW_SERVICE) as WindowManager }

    @Volatile private var broadcaster: LocalUdpBroadcaster? = null
    @Volatile private var showRoiOverlay = true
    @Volatile private var hideOverlays = false
    @Volatile private var running = false
    @Volatile private var stopping = false
    @Volatile var latestOnly = false
    @Volatile private var captureMode = PayloadMode.JPEG80
    @Volatile private var sendingFrame: FrameBuffer? = null

    private var captureThread: HandlerThread? = null
    private var captureHandler: Handler? = null
    private var inferenceThread: Thread? = null
    private var client: IosInferClient? = null
    private var projection: MediaProjection? = null
    private var projectionCallback: MediaProjection.Callback? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var imageReader: ImageReader? = null
    private var overlayView: LiveDetectionOverlayView? = null
    private var screenRoi = Roi(0, 0, SIDE, SIDE)
    private var sourceWidth = 0
    private var sourceHeight = 0

    private val statsRunnable = object : Runnable {
        override fun run() {
            stats.benchmarkSummary = benchmark.summary()
            latestSnapshot = stats.snapshot(running)
            if (running) uiHandler.postDelayed(this, 500)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopCaptureAndSelf()
            return START_NOT_STICKY
        }
        if (running || intent == null || intent.action != ACTION_START) return START_NOT_STICKY

        val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, 0)
        val resultData: Intent? = if (Build.VERSION.SDK_INT >= 33) {
            intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            intent.getParcelableExtra(EXTRA_RESULT_DATA)
        }
        if (resultData == null) {
            stats.status = "缺少投屏授权"
            stopCaptureAndSelf()
            return START_NOT_STICKY
        }

        val host = intent.getStringExtra(EXTRA_HOST) ?: IosInferConfig.DEFAULT_HOST
        val port = intent.getIntExtra(EXTRA_PORT, IosInferConfig.DEFAULT_PORT)
        latestOnly = intent.getBooleanExtra(EXTRA_LATEST_ONLY, false)
        applyPayloadSelection(intent.getIntExtra(EXTRA_PAYLOAD_SELECTION, 0))

        return try {
            startCaptureForeground()
            startProjection(
                resultCode, resultData, host, port,
                intent.getBooleanExtra(EXTRA_UDP_BROADCAST, false),
                intent.getBooleanExtra(EXTRA_SHOW_ROI, true),
                intent.getBooleanExtra(EXTRA_HIDE_OVERLAYS, false)
            )
            START_NOT_STICKY
        } catch (e: Throwable) {
            Log.e(TAG, "启动实时采集失败", e)
            stats.status = "启动失败: ${e.message ?: e.javaClass.simpleName}"
            stopCaptureAndSelf()
            START_NOT_STICKY
        }
    }

    private fun applyPayloadSelection(selection: Int) {
        val mode = if (selection in 1..PayloadMode.entries.size) {
            PayloadMode.entries[selection - 1]
        } else null
        benchmark.select(mode)
        captureMode = benchmark.currentMode()
        stats.benchmarkSummary = benchmark.summary()
    }

    private fun applyUdpBroadcast(enabled: Boolean) {
        val shouldRun = enabled && running
        stats.broadcastEnabled = shouldRun
        synchronized(broadcastLock) {
            if (!shouldRun) {
                broadcaster?.stop()
                broadcaster = null
            } else if (broadcaster == null) {
                broadcaster = LocalUdpBroadcaster().apply {
                    onPacketSent = { stats.broadcastSent.incrementAndGet() }
                    start()
                }
            }
        }
    }

    private fun applyShowRoiOverlay(enabled: Boolean) {
        showRoiOverlay = enabled
        if (Looper.myLooper() == Looper.getMainLooper()) {
            overlayView?.showRoiOverlay = enabled
        } else {
            uiHandler.post { overlayView?.showRoiOverlay = enabled }
        }
    }

    private fun applyHideOverlays(hidden: Boolean) {
        hideOverlays = hidden
        if (Looper.myLooper() == Looper.getMainLooper()) {
            overlayView?.showOverlays = !hidden
        } else {
            uiHandler.post { overlayView?.showOverlays = !hidden }
        }
    }

    private fun startProjection(
        resultCode: Int,
        resultData: Intent,
        host: String,
        port: Int,
        udpBroadcast: Boolean,
        roiOverlay: Boolean,
        hideOverlayLayers: Boolean
    ) {
        if (!Settings.canDrawOverlays(this)) throw SecurityException("缺少悬浮窗权限")
        // 提前加载 JNI，让启动失败能直接显示在面板，而不是在采集线程崩溃。
        NativeRoi.toString()

        running = true
        stopping = false
        runningInstance = this
        stats.status = "等待屏幕帧"
        applyUdpBroadcast(udpBroadcast)
        showRoiOverlay = roiOverlay
        hideOverlays = hideOverlayLayers

        synchronized(poolLock) {
            freeBuffers.clear()
            repeat(2) { freeBuffers.add(FrameBuffer()) }
        }
        captureThread = HandlerThread("screen-capture").also { it.start() }
        captureHandler = Handler(captureThread!!.looper)

        val metrics = DisplayMetrics()
        @Suppress("DEPRECATION")
        windowManager.defaultDisplay.getRealMetrics(metrics)
        sourceWidth = metrics.widthPixels
        sourceHeight = metrics.heightPixels
        if (sourceWidth < SIDE || sourceHeight < SIDE) {
            throw IllegalStateException("屏幕尺寸 ${sourceWidth}x${sourceHeight} 小于 320 ROI")
        }
        screenRoi = Roi.aroundCrosshair(sourceWidth, sourceHeight)
        addOverlay()

        val reader = ImageReader.newInstance(sourceWidth, sourceHeight, PixelFormat.RGBA_8888, 2)
        imageReader = reader
        reader.setOnImageAvailableListener({ onImageAvailable() }, captureHandler)

        val manager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        val mediaProjection = manager.getMediaProjection(resultCode, resultData)
        projection = mediaProjection
        val callback = object : MediaProjection.Callback() {
            override fun onStop() {
                if (!stopping) {
                    stats.status = "系统停止了投屏"
                    uiHandler.post { stopCaptureAndSelf() }
                }
            }
        }
        projectionCallback = callback
        mediaProjection.registerCallback(callback, captureHandler)

        virtualDisplay = mediaProjection.createVirtualDisplay(
            "yolo-ios-infer", sourceWidth, sourceHeight, metrics.densityDpi,
            DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, reader.surface, null, captureHandler
        )

        client = IosInferClient(host, port).apply {
            onRequestSent = {
                stats.sent.incrementAndGet()
                sendingFrame?.let {
                    it.sentAtNs = System.nanoTime()
                    it.sentAtMs = System.currentTimeMillis()
                }
            }
        }
        inferenceThread = thread(name = "ios-infer-serial") { inferenceLoop() }
        stats.status = "实时采集中"
        uiHandler.post(statsRunnable)
    }

    private fun acquireForCapture(): FrameBuffer? {
        synchronized(poolLock) {
            if (freeBuffers.isNotEmpty()) return freeBuffers.removeFirst()
        }
        // 两个缓冲分别被 worker 和待发送槽占用时，直接淘汰旧待发送帧并复用。
        val overwritten = slot.take()
        if (overwritten != null) stats.dropped.incrementAndGet()
        return overwritten
    }

    private fun releaseBuffer(frame: FrameBuffer) {
        synchronized(poolLock) { freeBuffers.addLast(frame) }
    }

    private fun onImageAvailable() {
        if (!running) return
        val reader = imageReader ?: return
        val image: Image = try {
            reader.acquireLatestImage() ?: return
        } catch (_: Exception) {
            return
        }
        var acquired: FrameBuffer? = null
        try {
            stats.captured.incrementAndGet()
            val frame = acquireForCapture()
            if (frame == null) {
                stats.dropped.incrementAndGet()
                return
            }
            acquired = frame
            frame.reset(frameIdGen.incrementAndGet(), captureMode, image.width, image.height)
            val plane = image.planes.firstOrNull()
            if (plane == null) {
                releaseBuffer(frame)
                acquired = null
                return
            }
            val (dst, nativeFormat) = when (frame.mode) {
                PayloadMode.RGB888 -> frame.rgb888 to NativeRoi.RGB_888
                PayloadMode.RGB565 -> frame.rgb565 to NativeRoi.RGB_565
                else -> frame.rgba to NativeRoi.RGBA_8888
            }
            val startNs = System.nanoTime()
            val ok = NativeRoi.crop320(
                plane.buffer, plane.buffer.position(), image.width, image.height,
                plane.rowStride, plane.pixelStride, screenRoi.left, screenRoi.top,
                dst, nativeFormat
            )
            frame.cropMs = (System.nanoTime() - startNs) / 1_000_000.0
            if (!ok) {
                releaseBuffer(frame)
                acquired = null
                return
            }
            slot.put(frame)?.let { old ->
                stats.dropped.incrementAndGet()
                releaseBuffer(old)
            }
            acquired = null // 所有权已经转交 slot / 推理线程
        } catch (e: Throwable) {
            acquired?.let { releaseBuffer(it) }
            Log.w(TAG, "Native 屏幕 ROI 失败", e)
        } finally {
            image.close()
        }
    }

    private fun inferenceLoop() {
        while (running) {
            val frame = slot.awaitTake(250) ?: continue
            if (!running) {
                releaseBuffer(frame)
                break
            }
            try {
                latestSentFrameId.set(frame.id)
                sendingFrame = frame
                val result = sendFrame(frame)
                sendingFrame = null
                val receivedAtNs = System.nanoTime()
                if (result != null) {
                    stats.received.incrementAndGet()
                    val timing = frame.timing(receivedAtNs)
                    val enriched = result.copy(encodeMs = result.encodeMs + frame.cropMs)
                    stats.onReceived(timing, enriched, frame.mode)

                    val scoreMs = (receivedAtNs - frame.capturedAtNs) / 1_000_000.0
                    benchmark.record(frame.mode, scoreMs)
                    captureMode = benchmark.currentMode()
                    stats.benchmarkSummary = benchmark.summary()

                    val accept = !latestOnly || timing.frameId == latestSentFrameId.get()
                    if (accept) {
                        broadcaster?.let { udp ->
                            val targets = LocalBroadcastProtocol.mapAndSort(
                                result.detections,
                                screenRoi,
                                frame.captureWidth,
                                frame.captureHeight,
                                sourceWidth,
                                sourceHeight
                            )
                            udp.submit(timing.receivedAtMs, targets)
                        }
                        stats.boxes = result.detections.size
                        stats.status = "已连接 · ${frame.mode.label} · 串行"
                        uiHandler.post {
                            if (running && (!latestOnly || timing.frameId == latestSentFrameId.get())) {
                                overlayView?.showResult(
                                    sourceWidth, sourceHeight, screenRoi, result.detections, timing.frameId
                                ) { drawnAtNs -> stats.onDrawn(timing, drawnAtNs) }
                            }
                        }
                    } else {
                        stats.stale.incrementAndGet()
                    }
                } else {
                    stats.dropped.incrementAndGet()
                    stats.boxes = 0
                    stats.status = "丢帧继续: ${client?.lastError ?: "未知错误"}"
                    uiHandler.post { if (running) overlayView?.clearBoxes() }
                }
            } catch (e: Throwable) {
                sendingFrame = null
                stats.dropped.incrementAndGet()
                stats.boxes = 0
                stats.status = "丢帧继续: ${e.message ?: e.javaClass.simpleName}"
                Log.w(IosInferConfig.TAG, "实时帧失败", e)
            } finally {
                releaseBuffer(frame)
            }
        }
        slot.clear()?.let { releaseBuffer(it) }
    }

    private fun sendFrame(frame: FrameBuffer): IosInferResult? {
        val liveClient = client ?: return null
        return when (frame.mode) {
            PayloadMode.RGB888 -> liveClient.inferRaw(
                IosProtocol.FMT_RGB888, frame.rgb888, frame.rgb888.size,
                IosInferConfig.LIVE_READ_TIMEOUT_MS, 0
            )
            PayloadMode.RGB565 -> liveClient.inferRaw(
                IosProtocol.FMT_RGB565, frame.rgb565, frame.rgb565.size,
                IosInferConfig.LIVE_READ_TIMEOUT_MS, 0
            )
            PayloadMode.JPEG70, PayloadMode.JPEG80 -> {
                val copyStartNs = System.nanoTime()
                frame.rgbaView.rewind()
                frame.bitmap.copyPixelsFromBuffer(frame.rgbaView)
                val copyMs = (System.nanoTime() - copyStartNs) / 1_000_000.0
                liveClient.inferJpeg(
                    frame.bitmap, frame.mode.jpegQuality,
                    IosInferConfig.LIVE_READ_TIMEOUT_MS, 0
                )?.let { it.copy(encodeMs = it.encodeMs + copyMs) }
            }
        }
    }

    private fun addOverlay() {
        val view = LiveDetectionOverlayView(this)
        view.showRoiOverlay = showRoiOverlay
        view.showOverlays = !hideOverlays
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.MATCH_PARENT,
            WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
                WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
                WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
            PixelFormat.TRANSLUCENT
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            if (Build.VERSION.SDK_INT >= 28) {
                layoutInDisplayCutoutMode =
                    WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_SHORT_EDGES
            }
        }
        windowManager.addView(view, params)
        overlayView = view
    }

    private fun startCaptureForeground() {
        val manager = getSystemService(NotificationManager::class.java)
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "iOS 实时推理", NotificationManager.IMPORTANCE_LOW)
        )
        val openApp = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE
        )
        val stop = PendingIntent.getService(
            this, 1,
            Intent(this, ScreenCaptureService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("正在向 iPhone 发送屏幕 ROI")
            .setContentText("320x320 · 载荷自动测速 · 单请求串行")
            .setSmallIcon(android.R.drawable.ic_menu_camera)
            .setContentIntent(openApp)
            .addAction(Notification.Action.Builder(null, "停止", stop).build())
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(
                NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun stopCaptureAndSelf() {
        if (stopping) return
        stopping = true
        running = false
        applyUdpBroadcast(false)
        if (runningInstance === this) runningInstance = null
        uiHandler.removeCallbacks(statsRunnable)

        slot.clear()?.let { releaseBuffer(it) }
        inferenceThread?.interrupt()
        runCatching { client?.close() }
        runCatching { virtualDisplay?.release() }
        runCatching { imageReader?.close() }
        projectionCallback?.let { callback -> runCatching { projection?.unregisterCallback(callback) } }
        runCatching { projection?.stop() }

        uiHandler.post {
            overlayView?.let { runCatching { windowManager.removeView(it) } }
            overlayView = null
        }
        captureThread?.quitSafely()
        latestSnapshot = stats.snapshot(false).copy(status = "已停止", boxes = 0)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    override fun onDestroy() {
        if (!stopping) stopCaptureAndSelf()
        super.onDestroy()
    }
}
