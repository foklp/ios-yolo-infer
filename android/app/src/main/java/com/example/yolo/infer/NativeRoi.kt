package com.example.yolo.infer

import java.nio.ByteBuffer

/** Native RGBA 屏幕源 -> 320x320 载荷，直接处理 rowStride/pixelStride。 */
object NativeRoi {
    const val RGBA_8888 = 0
    const val RGB_888 = 2
    const val RGB_565 = 4

    init {
        System.loadLibrary("roi_native")
    }

    /**
     * dst 为调用方长期复用的数组；Native 只写本次 ROI，不分配整屏图像。
     * format: 0=RGBA8888, 2=RGB888, 4=RGB565 little-endian。
     */
    external fun crop320(
        source: ByteBuffer,
        sourceBaseOffset: Int,
        imageWidth: Int,
        imageHeight: Int,
        rowStride: Int,
        pixelStride: Int,
        roiLeft: Int,
        roiTop: Int,
        dst: ByteArray,
        format: Int
    ): Boolean
}
