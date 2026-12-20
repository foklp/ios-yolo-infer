package com.example.yolo.infer

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Paint
import android.graphics.RectF
import android.graphics.Typeface
import android.util.AttributeSet
import android.view.View
import java.util.Locale
import kotlin.math.min

/**
 * 预览 + 画框：
 *   320 空间检测框 -> 通过 [Roi] 映射回源图坐标 -> 通过 fitCenter 映射到屏幕坐标。
 */
class PreviewOverlayView @JvmOverloads constructor(
    context: Context,
    attrs: AttributeSet? = null,
    defStyleAttr: Int = 0
) : View(context, attrs, defStyleAttr) {

    private var bitmap: Bitmap? = null
    private var roi: Roi? = null
    private var detections: List<IosProtocol.Detection> = emptyList()

    private val density = resources.displayMetrics.density

    private val imagePaint = Paint(Paint.FILTER_BITMAP_FLAG)

    private val boxPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2.2f * density
    }

    private val roiPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 1.4f * density
        color = Color.WHITE
        alpha = 140
        pathEffect = DashPathEffect(floatArrayOf(8f * density, 6f * density), 0f)
    }

    private val labelBgPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.FILL
    }

    private val labelTextPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = Color.WHITE
        textSize = 11f * density
        typeface = Typeface.DEFAULT_BOLD
    }

    private val hintPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = 0xFF888888.toInt()
        textSize = 14f * density
        textAlign = Paint.Align.CENTER
    }

    private val destRect = RectF()
    private val tmpRect = RectF()

    private val palette = intArrayOf(
        0xFFFF3B30.toInt(), // 0
        0xFF34C759.toInt(), // 1
        0xFF007AFF.toInt(), // 2
        0xFFFF9500.toInt(), // 3
        0xFFAF52DE.toInt(), // 4
        0xFFFFCC00.toInt(), // 5
        0xFF5AC8FA.toInt(), // 6
        0xFFFF2D55.toInt(), // 7
        0xFF00C7BE.toInt()  // 8
    )

    /** 只显示图片与 ROI，不画框 */
    fun setFrame(source: Bitmap?) {
        bitmap = source
        roi = source?.let { Roi.centerSquare(it.width, it.height) }
        detections = emptyList()
        invalidate()
    }

    /** 显示图片 + ROI + 检测框 */
    fun setResult(source: Bitmap?, roi: Roi?, dets: List<IosProtocol.Detection>) {
        bitmap = source
        this.roi = roi
        detections = dets
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val viewW = width.toFloat()
        val viewH = height.toFloat()
        val bmp = bitmap
        if (bmp == null || bmp.isRecycled) {
            canvas.drawText("选图后在这里预览并画框", viewW / 2f, viewH / 2f, hintPaint)
            return
        }

        val padding = 8f * density
        val availW = viewW - padding * 2
        val availH = viewH - padding * 2
        if (availW <= 0f || availH <= 0f) return

        // fitCenter：保持比例把源图放进控件
        val scale = min(availW / bmp.width, availH / bmp.height)
        val drawW = bmp.width * scale
        val drawH = bmp.height * scale
        val left = (viewW - drawW) / 2f
        val top = (viewH - drawH) / 2f
        destRect.set(left, top, left + drawW, top + drawH)

        canvas.drawBitmap(bmp, null, destRect, imagePaint)

        val r = roi ?: return

        // ROI 边界（虚线）
        mapImageRect(
            r.left.toFloat(),
            r.top.toFloat(),
            (r.left + r.width).toFloat(),
            (r.top + r.height).toFloat(),
            bmp,
            tmpRect
        )
        canvas.drawRect(tmpRect, roiPaint)

        // 检测框
        for (det in detections) {
            val mapped = r.mapRect(det.x1, det.y1, det.x2, det.y2)
            mapImageRect(mapped[0], mapped[1], mapped[2], mapped[3], bmp, tmpRect)
            val color = palette[((det.classId % palette.size) + palette.size) % palette.size]

            boxPaint.color = color
            canvas.drawRect(tmpRect, boxPaint)

            val label = "cls${det.classId} " + String.format(Locale.US, "%.2f", det.score)
            val textW = labelTextPaint.measureText(label)
            val labelHeight = labelTextPaint.textSize + 4f * density
            val labelLeft = tmpRect.left.coerceAtLeast(destRect.left)
            var labelTop = tmpRect.top - labelHeight
            if (labelTop < destRect.top) labelTop = tmpRect.top
            val labelRight = (labelLeft + textW + 6f * density).coerceAtMost(destRect.right)

            labelBgPaint.color = (color and 0x00FFFFFF) or 0xCC000000.toInt()
            canvas.drawRect(labelLeft, labelTop, labelRight, labelTop + labelHeight, labelBgPaint)
            canvas.drawText(
                label,
                labelLeft + 3f * density,
                labelTop + labelHeight - 3f * density,
                labelTextPaint
            )
        }
    }

    /** 源图像素矩形 -> 控件屏幕矩形 */
    private fun mapImageRect(x1: Float, y1: Float, x2: Float, y2: Float, bmp: Bitmap, out: RectF) {
        val sx = destRect.width() / bmp.width
        val sy = destRect.height() / bmp.height
        out.set(
            destRect.left + x1 * sx,
            destRect.top + y1 * sy,
            destRect.left + x2 * sx,
            destRect.top + y2 * sy
        )
    }
}
