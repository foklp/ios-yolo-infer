package com.example.yolo.infer

import android.app.Activity
import android.content.Intent
import android.content.SharedPreferences
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.text.InputType
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.AdapterView
import android.widget.ArrayAdapter
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.Spinner
import android.widget.Switch
import android.widget.TextView
import android.widget.Toast
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

class MainActivity : Activity() {

    private companion object {
        const val REQ_PICK_IMAGE = 1001
        const val REQ_SCREEN_CAPTURE = 1002
        const val PREF = "ios_infer"
        const val KEY_USE = "use_ios_infer"
        const val KEY_LATEST_ONLY = "latest_response_only"
        const val KEY_UDP_BROADCAST = "udp_broadcast"
        const val KEY_SHOW_ROI = "show_roi_overlay"
        const val KEY_HIDE_OVERLAYS = "hide_overlays"
        const val KEY_PAYLOAD_SELECTION = "payload_selection"
        const val KEY_HOST = "host"
        const val KEY_PORT = "port"
        const val MAX_LOGS = 20

        // iOS 风格配色
        val BG = 0xFFF2F2F7.toInt()
        val CARD = Color.WHITE
        val TEXT_PRIMARY = 0xFF1C1C1E.toInt()
        val TEXT_SECONDARY = 0xFF8E8E93.toInt()
        val TEXT_GROUP = 0xFF6E6E73.toInt()
        val BLUE = 0xFF007AFF.toInt()
        val FILL = 0xFFF2F2F7.toInt()
    }

    private val io = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())
    private lateinit var prefs: SharedPreferences
    private lateinit var client: IosInferClient

    // 面板状态
    private var busy = false
    private var connState = "未连接"
    private var lastRttMs: Long? = null
    private var lastInferMs: Int? = null
    private var recvCount = 0
    private var lastMode = "-"
    private var lastDetCount = 0
    private var lastDetections: List<IosProtocol.Detection> = emptyList()
    private val logs = ArrayDeque<String>()
    private val timeFormat = SimpleDateFormat("HH:mm:ss", Locale.US)

    // 画面
    private var sourceBitmap: Bitmap? = null
    private var sourceRoi: Roi? = null
    private var pendingInferAfterPick = false

    // 控件
    private lateinit var switchIos: Switch
    private lateinit var switchLatestOnly: Switch
    private lateinit var switchUdpBroadcast: Switch
    private lateinit var switchShowRoi: Switch
    private lateinit var switchHideOverlays: Switch
    private lateinit var spinnerPayload: Spinner
    private lateinit var editHost: EditText
    private lateinit var editPort: EditText
    private lateinit var btnEcho: Button
    private lateinit var btnPick: Button
    private lateinit var btnInfer: Button
    private lateinit var btnLive: Button
    private lateinit var tvPanel: TextView
    private lateinit var tvControl: TextView
    private lateinit var tvLog: TextView
    private lateinit var overlay: PreviewOverlayView
    private var pendingLiveStart = false

    private val liveRefresh = object : Runnable {
        override fun run() {
            refreshUi()
            mainHandler.postDelayed(this, 500)
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        prefs = getSharedPreferences(PREF, MODE_PRIVATE)
        // 先建客户端：界面初始化会触发开关监听器，避免 lateinit 未初始化。
        client = IosInferClient(
            host = prefs.getString(KEY_HOST, IosInferConfig.DEFAULT_HOST)
                ?: IosInferConfig.DEFAULT_HOST,
            port = prefs.getInt(KEY_PORT, IosInferConfig.DEFAULT_PORT)
        )
        buildUi()
        initState()
        ControlReceiver.startIfNeeded()
        mainHandler.post(liveRefresh)
    }

    override fun onResume() {
        super.onResume()
        if (pendingLiveStart && Settings.canDrawOverlays(this)) {
            pendingLiveStart = false
            requestScreenCapture()
        }
        refreshUi()
    }

    override fun onDestroy() {
        super.onDestroy()
        runCatching { client.close() }
        io.shutdownNow()
        mainHandler.removeCallbacksAndMessages(null)
    }

    // ------------------------------------------------------------------ iOS 风格 UI

    private lateinit var content: LinearLayout

    private fun dp(v: Int): Int = (v * resources.displayMetrics.density).toInt()

    private fun buildUi() {
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(18), dp(26), dp(18), dp(30))
            setBackgroundColor(BG)
        }
        content = root

        root.addView(TextView(this).apply {
            text = "核视 · 采集端"
            textSize = 32f
            setTextColor(TEXT_PRIMARY)
            setTypeface(Typeface.DEFAULT_BOLD)
        })
        root.addView(TextView(this).apply {
            text = "CoreSight Capture"
            textSize = 14f
            setTextColor(TEXT_SECONDARY)
            setPadding(0, dp(2), 0, dp(18))
        })

        // ---------------------------------------------------- 识别链路
        val conn = card("识别链路 · TCP ${IosInferConfig.DEFAULT_PORT}")

        switchIos = switchRow(conn, "USE_IOS_INFER", "总开关：关闭后断开 iOS 连接")
        switchLatestOnly = switchRow(conn, "仅接受最新回包", "串行请求，防止旧框覆盖新框")
        switchUdpBroadcast = switchRow(
            conn,
            "本机 UDP 坐标广播",
            "${LocalBroadcastProtocol.HOST}:${LocalBroadcastProtocol.PORT}"
        )

        spinnerPayload = Spinner(this).apply {
            adapter = ArrayAdapter(
                this@MainActivity,
                android.R.layout.simple_spinner_item,
                listOf("载荷：自动对比选最快", "JPEG70", "JPEG80", "RGB565", "RGB888")
            ).apply { setDropDownViewResource(android.R.layout.simple_spinner_dropdown_item) }
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { topMargin = dp(8) }
        }
        conn.addView(spinnerPayload)

        val endpointRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(10), 0, 0)
        }
        endpointRow.addView(smallLabel("IP"))
        editHost = field(hint = IosInferConfig.DEFAULT_HOST, numeric = false).apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(42), 1f)
        }
        endpointRow.addView(editHost)
        endpointRow.addView(smallLabel("端口").apply {
            setPadding(dp(10), 0, dp(8), 0)
        })
        editPort = field(hint = IosInferConfig.DEFAULT_PORT.toString(), numeric = true).apply {
            layoutParams = LinearLayout.LayoutParams(dp(84), dp(42))
        }
        endpointRow.addView(editPort)
        conn.addView(endpointRow)

        val buttonRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(0, dp(10), 0, 0)
        }
        btnEcho = secondaryButton("Echo 测试")
        btnPick = secondaryButton("选图")
        btnInfer = secondaryButton("推理")
        listOf(btnEcho, btnPick, btnInfer).forEach { btn ->
            buttonRow.addView(btn, LinearLayout.LayoutParams(0, dp(44), 1f).apply {
                marginEnd = dp(6)
            })
        }
        conn.addView(buttonRow)

        // ---------------------------------------------------- 叠加显示
        val overlays = card("叠加显示")
        switchShowRoi = switchRow(overlays, "显示 ROI 框与准星", "ROI 框 / 中心准星")
        switchHideOverlays = switchRow(overlays, "隐藏全部叠加层", "ROI 框 / 准星 / 检测框")

        // ---------------------------------------------------- 实时采集
        val live = card("实时采集")
        live.addView(TextView(this).apply {
            text = "采集屏幕 → 裁 320 ROI → 发 iPhone → 收框 → 映射屏幕坐标"
            textSize = 12f
            setTextColor(TEXT_SECONDARY)
            setPadding(0, 0, 0, dp(10))
        })
        btnLive = primaryButton("开始实时采集")
        live.addView(btnLive, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))

        // ---------------------------------------------------- 控制接收
        val control = card("键鼠控制接收 · UDP ${ControlProtocol.PORT}")
        control.addView(TextView(this).apply {
            text = "接收 iPhone 推理端的 dx/dy 与按键事件。当前只显示与记录，不注入触控。"
            textSize = 12f
            setTextColor(TEXT_SECONDARY)
            setPadding(0, 0, 0, dp(8))
        })
        tvControl = panelText()
        control.addView(tvControl)

        // ---------------------------------------------------- 运行面板
        val panel = card("运行面板")
        tvPanel = panelText()
        panel.addView(tvPanel)

        // ---------------------------------------------------- 画面
        val preview = card("画面回显")
        overlay = PreviewOverlayView(this).apply {
            setBackgroundColor(0xFFE9ECF1.toInt())
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                dp(300)
            )
        }
        preview.addView(overlay)

        // ---------------------------------------------------- 日志
        val logCard = card("事件日志")
        tvLog = TextView(this).apply {
            textSize = 11f
            setTextColor(0xFF4A5568.toInt())
            setTypeface(Typeface.MONOSPACE)
            setPadding(0, dp(4), 0, 0)
        }
        logCard.addView(tvLog)

        val hint = TextView(this).apply {
            text = "Echo 不依赖开关：发 1KB 测试包（fmt=3）→ 收 RESP → 校验 seq/ts 并显示 RTT。" +
                "推理需先打开 USE_IOS_INFER。"
            textSize = 11f
            setTextColor(TEXT_SECONDARY)
            setPadding(dp(4), dp(4), dp(4), dp(8))
        }
        root.addView(hint)

        val scroll = ScrollView(this).apply {
            isFillViewport = true
            addView(root)
        }
        setContentView(scroll)

        bindEvents()
    }

    private fun bindEvents() {
        switchIos.setOnCheckedChangeListener { _, checked ->
            prefs.edit().putBoolean(KEY_USE, checked).apply()
            if (!checked) {
                stopLiveCapture()
                io.execute { client.close() }
                connState = "未连接（USE_IOS_INFER 已关闭）"
                appendLog("USE_IOS_INFER 关闭，断开 iOS 连接")
            } else {
                appendLog("USE_IOS_INFER 打开")
            }
            refreshUi()
        }
        switchLatestOnly.setOnCheckedChangeListener { _, checked ->
            prefs.edit().putBoolean(KEY_LATEST_ONLY, checked).apply()
            ScreenCaptureService.setLatestOnly(checked)
            refreshUi()
        }
        switchUdpBroadcast.setOnCheckedChangeListener { _, checked ->
            prefs.edit().putBoolean(KEY_UDP_BROADCAST, checked).apply()
            ScreenCaptureService.setUdpBroadcast(checked)
            refreshUi()
        }
        switchShowRoi.setOnCheckedChangeListener { _, checked ->
            prefs.edit().putBoolean(KEY_SHOW_ROI, checked).apply()
            ScreenCaptureService.setShowRoiOverlay(checked)
            refreshUi()
        }
        switchHideOverlays.setOnCheckedChangeListener { _, checked ->
            prefs.edit().putBoolean(KEY_HIDE_OVERLAYS, checked).apply()
            ScreenCaptureService.setHideOverlays(checked)
            refreshUi()
        }
        spinnerPayload.onItemSelectedListener = object : AdapterView.OnItemSelectedListener {
            override fun onItemSelected(parent: AdapterView<*>?, view: View?, position: Int, id: Long) {
                prefs.edit().putInt(KEY_PAYLOAD_SELECTION, position).apply()
                ScreenCaptureService.setPayloadSelection(position)
            }

            override fun onNothingSelected(parent: AdapterView<*>?) = Unit
        }
        btnEcho.setOnClickListener { runEcho() }
        btnPick.setOnClickListener { pickImage() }
        btnInfer.setOnClickListener { onInferClicked() }
        btnLive.setOnClickListener { toggleLiveCapture() }
    }

    // ------------------------------------------------------------ UI 基础件

    private fun card(title: String): LinearLayout {
        val group = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(16), dp(14), dp(16), dp(16))
            background = GradientDrawable().apply {
                setColor(CARD)
                cornerRadius = dp(18).toFloat()
            }
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { bottomMargin = dp(14) }
        }
        group.addView(TextView(this).apply {
            text = title
            textSize = 12f
            setTextColor(TEXT_GROUP)
            setPadding(0, 0, 0, dp(4))
        })
        content.addView(group)
        return group
    }

    private fun switchRow(parent: LinearLayout, title: String, desc: String): Switch {
        val row = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(0, dp(8), 0, dp(8))
        }
        val labels = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        labels.addView(TextView(this).apply {
            text = title
            textSize = 15f
            setTextColor(TEXT_PRIMARY)
        })
        labels.addView(TextView(this).apply {
            text = desc
            textSize = 12f
            setTextColor(TEXT_SECONDARY)
        })
        row.addView(labels, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
        val sw = Switch(this).apply {
            setPadding(0, 0, 0, 0)
        }
        row.addView(sw, LinearLayout.LayoutParams(
            ViewGroup.LayoutParams.WRAP_CONTENT,
            ViewGroup.LayoutParams.WRAP_CONTENT
        ))
        parent.addView(row)
        return sw
    }

    private fun field(hint: String, numeric: Boolean): EditText = EditText(this).apply {
        this.hint = hint
        textSize = 14f
        inputType = if (numeric) InputType.TYPE_CLASS_NUMBER else InputType.TYPE_CLASS_TEXT
        setSingleLine(true)
        setTextColor(TEXT_PRIMARY)
        setHintTextColor(TEXT_SECONDARY)
        setPadding(dp(10), 0, dp(10), 0)
        background = GradientDrawable().apply {
            setColor(FILL)
            cornerRadius = dp(10).toFloat()
        }
    }

    private fun smallLabel(text: String): TextView = TextView(this).apply {
        this.text = text
        textSize = 13f
        setTextColor(TEXT_SECONDARY)
    }

    private fun panelText(): TextView = TextView(this).apply {
        textSize = 11f
        setTextColor(0xFF3A3A3C.toInt())
        setTypeface(Typeface.MONOSPACE)
        setPadding(0, dp(4), 0, 0)
    }

    private fun primaryButton(label: String): Button = Button(this).apply {
        text = label
        textSize = 15f
        isAllCaps = false
        setTextColor(Color.WHITE)
        setPadding(0, dp(12), 0, dp(12))
        background = GradientDrawable().apply {
            setColor(BLUE)
            cornerRadius = dp(12).toFloat()
        }
    }

    private fun secondaryButton(label: String): Button = Button(this).apply {
        text = label
        textSize = 13f
        isAllCaps = false
        setTextColor(BLUE)
        setPadding(0, dp(8), 0, dp(8))
        background = GradientDrawable().apply {
            setColor(0xFFEAF2FF.toInt())
            cornerRadius = dp(10).toFloat()
        }
    }

    // ------------------------------------------------------------ 初始值

    private fun initState() {
        editHost.setText(prefs.getString(KEY_HOST, IosInferConfig.DEFAULT_HOST))
        editPort.setText(prefs.getInt(KEY_PORT, IosInferConfig.DEFAULT_PORT).toString())
        switchIos.isChecked = prefs.getBoolean(KEY_USE, IosInferConfig.USE_IOS_INFER)
        switchLatestOnly.isChecked = prefs.getBoolean(KEY_LATEST_ONLY, false)
        switchUdpBroadcast.isChecked = prefs.getBoolean(KEY_UDP_BROADCAST, false)
        switchShowRoi.isChecked = prefs.getBoolean(KEY_SHOW_ROI, true)
        switchHideOverlays.isChecked = prefs.getBoolean(KEY_HIDE_OVERLAYS, false)
        spinnerPayload.setSelection(prefs.getInt(KEY_PAYLOAD_SELECTION, 0))
        refreshUi()
        appendLog("就绪：默认地址 ${IosInferConfig.DEFAULT_HOST}:${IosInferConfig.DEFAULT_PORT}（TCP）")
    }

    // ------------------------------------------------------------------ 面板

    private fun refreshUi() {
        val host = editHost.text.toString().trim().ifEmpty { IosInferConfig.DEFAULT_HOST }
        val port = editPort.text.toString().trim().toIntOrNull() ?: IosInferConfig.DEFAULT_PORT

        val live = ScreenCaptureService.latestSnapshot
        val shownRtt = if (live.running) live.rttMs else lastRttMs
        val shownInfer = if (live.running) live.inferMs else lastInferMs
        val shownBoxes = if (live.running) live.boxes else lastDetCount
        val control = ControlReceiver.state

        tvControl.text = buildString {
            append("状态: ").append(control.status).append('\n')
            append("对端 IP: ").append(control.peer).append('\n')
            append("接收 fps: ").append(String.format(Locale.US, "%.1f", control.recvFps))
            append("  |  累计事件: ").append(control.packets).append('\n')
            append("最近事件: ").append(control.lastEvent?.summary() ?: "-").append('\n')
            append("序号: ").append(control.lastEvent?.seq ?: "-")
            append("  |  时间戳: ").append(control.lastEvent?.tsMs ?: "-")
        }

        tvPanel.text = buildString {
            append("iOS 连接状态: ").append(if (live.running) live.status else connState).append('\n')
            append("采集 fps: ").append(String.format(Locale.US, "%.1f", live.captureFps))
            append("  |  发送 fps: ").append(String.format(Locale.US, "%.1f", live.sendFps)).append('\n')
            append("UDP 发送 fps: ").append(String.format(Locale.US, "%.1f", live.broadcastFps))
            append("  |  累计包: ").append(live.broadcastPackets).append('\n')
            append("本机广播: ").append(if (switchUdpBroadcast.isChecked) "开" else "关")
                .append("  |  ${LocalBroadcastProtocol.HOST}:${LocalBroadcastProtocol.PORT}\n")
            append("iOS RTT: ").append(shownRtt?.let { "$it ms" } ?: "-").append('\n')
            append("iOS infer_ms: ").append(shownInfer?.let { "$it ms" } ?: "-").append('\n')
            append("当前框数: ").append(shownBoxes)
            append("  |  收包数: ").append(if (live.running) live.receivedFrames else recvCount).append('\n')
            append("载荷: ").append(live.payloadMode)
            append("  |  编码+裁剪: ").append(String.format(Locale.US, "%.2f", live.encodeMs)).append(" ms\n")
            append("发送写: ").append(String.format(Locale.US, "%.2f", live.sendMs)).append(" ms")
            append("  |  回包等待: ").append(String.format(Locale.US, "%.2f", live.waitMs)).append(" ms\n")
            append("真实 e2e(采集→画框): ")
                .append(live.e2eMs?.let { String.format(Locale.US, "%.1f ms", it) } ?: "-").append('\n')
            append("丢帧数: ").append(live.droppedFrames)
            append("  |  旧回包丢弃: ").append(live.staleResponses).append('\n')
            append("目标地址: ").append(host).append(':').append(port).append(" (TCP)\n")
            append("USE_IOS_INFER: ").append(if (switchIos.isChecked) "开" else "关")
            append("  |  仅最新回包: ").append(if (switchLatestOnly.isChecked) "开" else "关").append('\n')
            append("模式: ").append(if (live.running) "实时 320 ROI 串行" else lastMode).append('\n')
            append(live.benchmarkSummary)
        }

        val manualEnabled = !busy && !live.running
        btnEcho.isEnabled = manualEnabled
        btnPick.isEnabled = manualEnabled
        btnInfer.isEnabled = manualEnabled && switchIos.isChecked
        btnLive.isEnabled = switchIos.isChecked || live.running
        btnLive.text = if (live.running) "停止实时采集" else "开始实时采集"
    }

    private fun setBusy(value: Boolean) {
        busy = value
        refreshUi()
    }

    private fun appendLog(line: String) {
        logs.addFirst("[${timeFormat.format(Date())}] $line")
        while (logs.size > MAX_LOGS) logs.removeLast()
        tvLog.text = logs.joinToString("\n")
    }

    private fun toast(msg: String) {
        Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
    }

    private fun readEndpoint(): Pair<String, Int>? {
        val host = editHost.text.toString().trim().ifEmpty { IosInferConfig.DEFAULT_HOST }
        val port = editPort.text.toString().trim().toIntOrNull()
        if (port == null || port !in 1..65535) {
            toast("端口需在 1~65535")
            return null
        }
        prefs.edit().putString(KEY_HOST, host).putInt(KEY_PORT, port).apply()
        return host to port
    }

    // ------------------------------------------------------ 实时采集 / 悬浮窗

    private fun toggleLiveCapture() {
        if (ScreenCaptureService.latestSnapshot.running) {
            stopLiveCapture()
            return
        }
        if (!switchIos.isChecked) {
            toast("请先打开 USE_IOS_INFER")
            return
        }
        if (readEndpoint() == null) return
        if (!Settings.canDrawOverlays(this)) {
            pendingLiveStart = true
            toast("请允许悬浮窗，用于在屏幕上画检测框")
            startActivity(
                Intent(
                    Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:$packageName")
                )
            )
            return
        }
        requestScreenCapture()
    }

    private fun requestScreenCapture() {
        val manager = getSystemService(MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
        appendLog("请求屏幕采集权限")
        startActivityForResult(manager.createScreenCaptureIntent(), REQ_SCREEN_CAPTURE)
    }

    private fun startLiveCapture(resultCode: Int, data: Intent) {
        val (host, port) = readEndpoint() ?: return
        val intent = Intent(this, ScreenCaptureService::class.java).apply {
            action = ScreenCaptureService.ACTION_START
            putExtra(ScreenCaptureService.EXTRA_RESULT_CODE, resultCode)
            putExtra(ScreenCaptureService.EXTRA_RESULT_DATA, data)
            putExtra(ScreenCaptureService.EXTRA_HOST, host)
            putExtra(ScreenCaptureService.EXTRA_PORT, port)
            putExtra(
                ScreenCaptureService.EXTRA_LATEST_ONLY,
                switchLatestOnly.isChecked
            )
            putExtra(
                ScreenCaptureService.EXTRA_PAYLOAD_SELECTION,
                spinnerPayload.selectedItemPosition
            )
            putExtra(
                ScreenCaptureService.EXTRA_UDP_BROADCAST,
                switchUdpBroadcast.isChecked
            )
            putExtra(
                ScreenCaptureService.EXTRA_SHOW_ROI,
                switchShowRoi.isChecked
            )
            putExtra(
                ScreenCaptureService.EXTRA_HIDE_OVERLAYS,
                switchHideOverlays.isChecked
            )
        }
        try {
            if (Build.VERSION.SDK_INT >= 26) startForegroundService(intent) else startService(intent)
            appendLog("实时闭环启动：$host:$port，Native 320 ROI，四载荷测速，串行")
        } catch (e: Exception) {
            appendLog("实时启动失败: ${e.message ?: e.javaClass.simpleName}")
            toast("启动失败：${e.message ?: e.javaClass.simpleName}")
        }
    }

    private fun stopLiveCapture() {
        if (!ScreenCaptureService.latestSnapshot.running) return
        startService(
            Intent(this, ScreenCaptureService::class.java)
                .setAction(ScreenCaptureService.ACTION_STOP)
        )
        appendLog("停止实时采集")
    }

    // ------------------------------------------------------------------ Echo

    private fun runEcho() {
        val (host, port) = readEndpoint() ?: return
        setBusy(true)
        connState = "连接中 $host:$port …"
        refreshUi()
        io.execute {
            client.updateEndpoint(host, port)
            val result = client.echo()
            mainHandler.post {
                setBusy(false)
                if (result == null) {
                    connState = "未连接（${client.lastError ?: "Echo 失败"}）"
                    appendLog("Echo 失败: ${client.lastError ?: "未知错误"}")
                } else {
                    connState = "已连接 $host:$port"
                    lastRttMs = result.rttMs
                    lastInferMs = result.inferMs
                    recvCount += 1
                    lastMode = "Echo 1KB"
                    lastDetCount = 0
                    lastDetections = emptyList()
                    sourceBitmap?.let { bmp -> overlay.setFrame(bmp) }
                    appendLog(
                        "Echo OK seq=${result.seq}，1KB → RESP，" +
                            "rtt=${result.rttMs}ms，infer_ms=${result.inferMs}"
                    )
                }
                refreshUi()
            }
        }
    }

    // ------------------------------------------------------------------ 选图 / 推理

    private fun pickImage() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = "image/*"
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivityForResult(intent, REQ_PICK_IMAGE)
    }

    private fun onInferClicked() {
        if (!switchIos.isChecked) {
            toast("请先打开 USE_IOS_INFER")
            return
        }
        if (sourceBitmap == null) {
            pendingInferAfterPick = true
            toast("先选一张图")
            pickImage()
            return
        }
        runInference()
    }

    @Deprecated("Activity 原生 API，避免引入 AndroidX")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_SCREEN_CAPTURE) {
            if (resultCode == RESULT_OK && data != null) {
                startLiveCapture(resultCode, data)
            } else {
                appendLog("用户取消了屏幕采集授权")
            }
            return
        }
        if (requestCode != REQ_PICK_IMAGE || resultCode != RESULT_OK) return
        val uri: Uri = data?.data ?: return

        setBusy(true)
        io.execute {
            val bmp = decodeBitmap(uri)
            mainHandler.post {
                setBusy(false)
                if (bmp == null) {
                    appendLog("图片解码失败")
                    pendingInferAfterPick = false
                    refreshUi()
                    return@post
                }
                sourceBitmap = bmp
                sourceRoi = Roi.centerSquare(bmp.width, bmp.height)
                lastDetections = emptyList()
                lastDetCount = 0
                overlay.setFrame(bmp)
                appendLog("已选图 ${bmp.width}x${bmp.height}，ROI=$sourceRoi")
                refreshUi()
                if (pendingInferAfterPick) {
                    pendingInferAfterPick = false
                    runInference()
                }
            }
        }
    }

    private fun decodeBitmap(uri: Uri): Bitmap? {
        return try {
            val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
            contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, bounds)
            }
            val maxSide = maxOf(bounds.outWidth, bounds.outHeight)
            var sample = 1
            while (maxSide > 0 && maxSide / sample > 2048) sample *= 2
            val opts = BitmapFactory.Options().apply { inSampleSize = sample }
            contentResolver.openInputStream(uri)?.use {
                BitmapFactory.decodeStream(it, null, opts)
            }
        } catch (e: Exception) {
            null
        }
    }

    private fun runInference() {
        val (host, port) = readEndpoint() ?: return
        val source = sourceBitmap ?: return
        val roi = sourceRoi ?: Roi.centerSquare(source.width, source.height)

        setBusy(true)
        connState = "连接中 $host:$port …"
        refreshUi()

        io.execute {
            val input = cropRoiTo320(source, roi, IosProtocol.INPUT_SIZE)
            client.updateEndpoint(host, port)
            val result = client.infer(input)
            if (input !== source) input.recycle()

            mainHandler.post {
                setBusy(false)
                if (result == null) {
                    connState = "未连接（${client.lastError ?: "推理失败"}）"
                    appendLog("推理失败: ${client.lastError ?: "未知错误"}")
                } else {
                    connState = "已连接 $host:$port"
                    lastRttMs = result.rttMs
                    lastInferMs = result.inferMs
                    recvCount += 1
                    lastMode = "推理 JPEG80"
                    lastDetCount = result.detections.size
                    lastDetections = result.detections
                    overlay.setResult(source, roi, result.detections)
                    appendLog(
                        "推理 OK: ${result.detections.size} 框，" +
                            "infer_ms=${result.inferMs}，rtt=${result.rttMs}ms"
                    )
                }
                refreshUi()
            }
        }
    }
}
