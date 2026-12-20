package com.example.yolo.infer

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * iOS 推理端二进制协议（与 ios_infer/Sources/Protocol/Proto.swift 完全一致）。
 *
 * TCP 帧：[u32 大端 长度 N][N 字节消息体]
 * 消息体字段全部小端：
 *   请求 "YOLO" + seq(u32) + ts_ms(u64) + w(u16) + h(u16) + fmt(u8) + len(u32) + payload
 *   响应 "RESP" + seq(u32) + ts_ms(u64) + infer_ms(u32) + count(u16) + count*(6*f32)
 *
 * 本文件不依赖 Android API，方便在 JVM 上单测。
 */
object IosProtocol {
    const val REQ_MAGIC = "YOLO"
    const val RESP_MAGIC = "RESP"

    /** "YOLO"(4) + seq(4) + ts(8) + w(2) + h(2) + fmt(1) + len(4) */
    const val REQ_HEADER_SIZE = 25
    /** "RESP"(4) + seq(4) + ts(8) + infer_ms(4) + count(2) */
    const val RESP_HEADER_SIZE = 22
    /** x1,y1,x2,y2,score,class_id 各 4 字节 */
    const val DETECTION_SIZE = 24
    const val MAX_PAYLOAD = 8 * 1024 * 1024

    /** 模型固定 320x320 */
    const val INPUT_SIZE = 320

    const val FMT_JPEG = 1
    const val FMT_RGB888 = 2
    /** Echo：服务端只回填 seq/ts，不推理 */
    const val FMT_ECHO = 3

    /** Echo 测试包大小：1KB */
    const val ECHO_PAYLOAD_SIZE = 1024

    data class Detection(
        val x1: Float,
        val y1: Float,
        val x2: Float,
        val y2: Float,
        val score: Float,
        val classId: Int
    )

    data class Response(
        val seq: Int,
        val tsMs: Long,
        val inferMs: Int,
        /** 坐标位于 320x320 输入空间，原点左上 */
        val detections: List<Detection>
    )

    /** 组一条请求消息体（不含 4 字节长度前缀）。 */
    fun encodeRequest(
        seq: Int,
        tsMs: Long,
        width: Int,
        height: Int,
        fmt: Int,
        payload: ByteArray
    ): ByteArray {
        val body = ByteBuffer.allocate(REQ_HEADER_SIZE + payload.size).order(ByteOrder.LITTLE_ENDIAN)
        body.put(REQ_MAGIC.toByteArray(Charsets.US_ASCII))
        body.putInt(seq)
        body.putLong(tsMs)
        body.putShort(width.toShort())
        body.putShort(height.toShort())
        body.put(fmt.toByte())
        body.putInt(payload.size)
        body.put(payload)
        return body.array()
    }

    /**
     * Echo 的 1KB 测试包内容。服务端不校验内容，只回填 seq/ts，
     * 所以用固定 pattern 方便抓包时肉眼确认。
     */
    fun encodeEchoPayload(size: Int = ECHO_PAYLOAD_SIZE): ByteArray {
        val pattern = "YOLO-ECHO-1KB-TEST".toByteArray(Charsets.US_ASCII)
        return ByteArray(size) { i -> pattern[i % pattern.size] }
    }

    /** 解析响应消息体（不含长度前缀）。 */
    fun decodeResponse(body: ByteArray): Response {
        require(body.size >= RESP_HEADER_SIZE) {
            "响应长度不足：${body.size} < $RESP_HEADER_SIZE"
        }
        val buf = ByteBuffer.wrap(body).order(ByteOrder.LITTLE_ENDIAN)
        val magic = ByteArray(4).also { buf.get(it) }
        val magicStr = String(magic, Charsets.US_ASCII)
        require(magicStr == RESP_MAGIC) { "响应 magic 错误：$magicStr" }

        val seq = buf.int
        val tsMs = buf.long
        val inferMs = buf.int
        val count = buf.short.toInt() and 0xFFFF
        val expected = RESP_HEADER_SIZE + count * DETECTION_SIZE
        require(body.size >= expected) {
            "响应长度与 count 不符：$count 个框需要 $expected 字节，实际 ${body.size}"
        }

        val dets = ArrayList<Detection>(count)
        repeat(count) {
            dets.add(
                Detection(
                    x1 = buf.float,
                    y1 = buf.float,
                    x2 = buf.float,
                    y2 = buf.float,
                    score = buf.float,
                    classId = buf.float.toInt()
                )
            )
        }
        return Response(seq = seq, tsMs = tsMs, inferMs = inferMs, detections = dets)
    }
}

/** 320x320 ROI 在源图（相机帧/照片）坐标系中的位置。 */
data class Roi(val left: Int, val top: Int, val width: Int, val height: Int) {
    /** 320 空间 x -> 源图 x */
    fun mapX(x: Float): Float = left + x * width / IosProtocol.INPUT_SIZE

    /** 320 空间 y -> 源图 y */
    fun mapY(y: Float): Float = top + y * height / IosProtocol.INPUT_SIZE

    /** 把 320 空间的框映射回源图矩形 [x1, y1, x2, y2] */
    fun mapRect(x1: Float, y1: Float, x2: Float, y2: Float): FloatArray =
        floatArrayOf(mapX(x1), mapY(y1), mapX(x2), mapY(y2))

    companion object {
        /** 以短边为边长，取源图正中心的正方形 ROI（后续缩放到 320x320 发送）。 */
        fun centerSquare(imageWidth: Int, imageHeight: Int): Roi {
            require(imageWidth > 0 && imageHeight > 0)
            val side = minOf(imageWidth, imageHeight)
            val left = (imageWidth - side) / 2
            val top = (imageHeight - side) / 2
            return Roi(left, top, side, side)
        }
    }
}

/** 兼容旧名字（文档/调用方可能仍引用 IosDetection） */
typealias IosDetection = IosProtocol.Detection
