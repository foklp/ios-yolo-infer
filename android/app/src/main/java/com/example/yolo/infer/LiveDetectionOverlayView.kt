package com.example.yolo.infer

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.RectF
import android.view.View
import java.util.Locale

/** 全屏透明悬浮层：画准星、320 ROI 和已经映射回屏幕坐标的检测框。 */
class LiveDetectionOverlayView(context: Context) : View(context) {
    private var roi: Roi? = null
    private var captureWidth = 0
    private var captureHeight = 0
    private var detections: List<IosProtocol.Detection> = emptyList()
    private var drawCallback: ((Long) -> Unit)? = null

    /** 仅控制 ROI 虚线框与中心十字的绘制，不影响检测框与 e2e 回调。 */
    var showRoiOverlay: Boolean = true
        set(value) {
            if (field == value) return
            field = value
            postInvalidate()
        }

    /** 总开关：false 时 ROI 框、准星、检测框全部不画，采集/传输/广播不受影响。 */
    var showOverlays: Boolean = true
        set(value) {
            if (field == value) return
            field = value
            postInvalidate()
        }

    private val density = resources.displayMetrics.density
    private val boxPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2f * density
    }
    private val roiPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        color = Color.WHITE
        alpha = 150
        strokeWidth = 1f * density
        pathEffect = DashPathEffect(floatArrayOf(8f * density, 5f * density), 0f)
    }
    private val crosshairPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xFF00FF88.toInt()
        strokeWidth = 1.5f * density
    }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = 10f * density
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val rect = RectF()
    private val palette = intArrayOf(
        0xFFFF3B30.toInt(), 0xFF34C759.toInt(), 0xFF007AFF.toInt(),
        0xFFFF9500.toInt(), 0xFFAF52DE.toInt(), 0xFFFFCC00.toInt(),
        0xFF5AC8FA.toInt(), 0xFFFF2D55.toInt(), 0xFF00C7BE.toInt()
    )

    fun showResult(
        sourceWidth: Int,
        sourceHeight: Int,
        sourceRoi: Roi,
        boxes: List<IosProtocol.Detection>,
        frameId: Long,
        onDrawn: (drawnAtNs: Long) -> Unit
    ) {
        captureWidth = sourceWidth
        captureHeight = sourceHeight
        roi = sourceRoi
        detections = boxes
        drawCallback = onDrawn
        postInvalidate()
    }

    fun clearBoxes() {
        detections = emptyList()
        postInvalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!showOverlays) {
            // 总开关关闭：一个像素都不画，只把 e2e 回调继续跑下去。
            fireDrawCallback()
            return
        }
        if (width <= 0 || height <= 0) return

        val r = roi
        if (r == null || captureWidth <= 0 || captureHeight <= 0) {
            if (showRoiOverlay) drawCrosshair(canvas, width / 2f, height / 2f)
            return
        }
        val sx = width.toFloat() / captureWidth
        val sy = height.toFloat() / captureHeight

        if (showRoiOverlay) {
            // 十字画在 ROI 中心锚点，与采集裁剪使用的 ROI 完全一致。
            drawCrosshair(
                canvas,
                (r.left + r.width / 2f) * sx,
                (r.top + r.height / 2f) * sy
            )
            rect.set(
                r.left * sx, r.top * sy,
                (r.left + r.width) * sx, (r.top + r.height) * sy
            )
            canvas.drawRect(rect, roiPaint)
        }

        for (det in detections) {
            val mapped = r.mapRect(det.x1, det.y1, det.x2, det.y2)
            rect.set(mapped[0] * sx, mapped[1] * sy, mapped[2] * sx, mapped[3] * sy)
            val color = palette[((det.classId % palette.size) + palette.size) % palette.size]
            boxPaint.color = color
            canvas.drawRect(rect, boxPaint)

            val label = "cls${det.classId} " + String.format(Locale.US, "%.2f", det.score)
            val textWidth = textPaint.measureText(label)
            val labelHeight = textPaint.textSize + 4f * density
            val top = if (rect.top - labelHeight >= 0) rect.top - labelHeight else rect.top
            labelPaint.color = (color and 0x00FFFFFF) or 0xCC000000.toInt()
            canvas.drawRect(rect.left, top, rect.left + textWidth + 4f * density, top + labelHeight, labelPaint)
            canvas.drawText(label, rect.left + 2f * density, top + labelHeight - 2f * density, textPaint)
        }

        // e2e 以真正执行悬浮层 onDraw 为终点，而不是以收到网络包为终点。
        fireDrawCallback()
    }

    private fun fireDrawCallback() {
        val callback = drawCallback ?: return
        drawCallback = null
        callback(System.nanoTime())
    }

    private fun drawCrosshair(canvas: Canvas, cx: Float, cy: Float) {
        val arm = 10f * density
        canvas.drawLine(cx - arm, cy, cx + arm, cy, crosshairPaint)
        canvas.drawLine(cx, cy - arm, cx, cy + arm, crosshairPaint)
    }
}
