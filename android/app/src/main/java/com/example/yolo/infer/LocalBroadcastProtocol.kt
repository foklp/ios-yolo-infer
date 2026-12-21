package com.example.yolo.infer

import java.nio.ByteBuffer
import java.nio.ByteOrder

/** 本机 UDP 广播协议：全部小端，无对齐填充。 */
object LocalBroadcastProtocol {
    const val HOST = "127.0.0.1"
    const val PORT = 10001
    const val HEADER_SIZE = 14 // YOLO(4) + ts_ms(8) + count(2)
    const val TARGET_SIZE = 30 // 6 个坐标 float + conf float + class_id int16

    data class Target(
        val x1: Float,
        val y1: Float,
        val x2: Float,
        val y2: Float,
        val cx: Float,
        val cy: Float,
        val conf: Float,
        val classId: Int,
        val distanceSquared: Float
    )

    /**
     * 320 ROI -> 采集坐标（加 ROI 偏移）-> 屏幕像素（独立 x/y 缩放）。
     * 排序：离屏幕准星距离升序；距离相同则置信度降序。
     */
    fun mapAndSort(
        detections: List<IosProtocol.Detection>,
        roi: Roi,
        captureWidth: Int,
        captureHeight: Int,
        screenWidth: Int,
        screenHeight: Int,
        crosshairX: Float = screenWidth / 2f,
        crosshairY: Float = screenHeight / 2f
    ): List<Target> {
        require(captureWidth > 0 && captureHeight > 0 && screenWidth > 0 && screenHeight > 0)
        val scaleX = screenWidth.toFloat() / captureWidth
        val scaleY = screenHeight.toFloat() / captureHeight

        return detections.map { det ->
            val mapped = roi.mapRect(det.x1, det.y1, det.x2, det.y2)
            val x1 = mapped[0] * scaleX
            val y1 = mapped[1] * scaleY
            val x2 = mapped[2] * scaleX
            val y2 = mapped[3] * scaleY
            val cx = (x1 + x2) / 2f
            val cy = (y1 + y2) / 2f
            val dx = cx - crosshairX
            val dy = cy - crosshairY
            Target(
                x1 = x1,
                y1 = y1,
                x2 = x2,
                y2 = y2,
                cx = cx,
                cy = cy,
                conf = det.score,
                classId = det.classId,
                distanceSquared = dx * dx + dy * dy
            )
        }.sortedWith(compareBy<Target> { it.distanceSquared }.thenByDescending { it.conf })
    }

    fun encode(tsMs: Long, targets: List<Target>): ByteArray {
        require(targets.size <= 0xFFFF)
        val buffer = ByteBuffer.allocate(HEADER_SIZE + targets.size * TARGET_SIZE)
            .order(ByteOrder.LITTLE_ENDIAN)
        buffer.put(IosProtocol.REQ_MAGIC.toByteArray(Charsets.US_ASCII))
        buffer.putLong(tsMs)
        buffer.putShort(targets.size.toShort())
        for (target in targets) {
            buffer.putFloat(target.x1)
            buffer.putFloat(target.y1)
            buffer.putFloat(target.x2)
            buffer.putFloat(target.y2)
            buffer.putFloat(target.cx)
            buffer.putFloat(target.cy)
            buffer.putFloat(target.conf)
            buffer.putShort(target.classId.toShort())
        }
        return buffer.array()
    }

    fun encodeEmpty(tsMs: Long): ByteArray = encode(tsMs, emptyList())
}
