package com.example.yolo.infer

import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * 控制通道协议（UDP 10002），与 iOS 端 ControlProtocol.swift 逐字段对应。
 *
 * 固定 24 字节，全部小端：
 * ```
 * 0  char[4] "CSCT"   4  u8 版本
 * 5  u8      事件类型  6  u32 序号
 * 10 u64     时间戳ms  18 i16 dx
 * 20 i16     dy       22 i16 按键码
 * ```
 */
object ControlProtocol {
    const val PORT = 10002
    const val PACKET_SIZE = 24
    const val VERSION = 1

    const val TYPE_MOUSE_MOVE = 1
    const val TYPE_KEY_DOWN = 2
    const val TYPE_KEY_UP = 3

    val MAGIC = byteArrayOf(
        'C'.code.toByte(),
        'S'.code.toByte(),
        'C'.code.toByte(),
        'T'.code.toByte()
    )

    data class Event(
        val type: Int,
        val seq: Long,
        val tsMs: Long,
        val dx: Int,
        val dy: Int,
        val key: Int
    ) {
        val typeName: String
            get() = when (type) {
                TYPE_MOUSE_MOVE -> "鼠标移动"
                TYPE_KEY_DOWN -> "按键按下"
                TYPE_KEY_UP -> "按键抬起"
                else -> "未知($type)"
            }

        fun summary(): String = when (type) {
            TYPE_MOUSE_MOVE -> "鼠标移动 dx=$dx dy=$dy"
            else -> "${typeName} ${keyName(key)}"
        }
    }

    fun decode(data: ByteArray, length: Int): Event? {
        if (length < PACKET_SIZE) return null
        for (i in MAGIC.indices) {
            if (data[i] != MAGIC[i]) return null
        }
        val buffer = ByteBuffer.wrap(data, 0, PACKET_SIZE).order(ByteOrder.LITTLE_ENDIAN)
        buffer.position(4)
        val version = buffer.get().toInt() and 0xFF
        if (version != VERSION) return null
        val type = buffer.get().toInt() and 0xFF
        if (type !in TYPE_MOUSE_MOVE..TYPE_KEY_UP) return null
        val seq = buffer.getInt().toLong() and 0xFFFFFFFFL
        val tsMs = buffer.getLong()
        val dx = buffer.getShort().toInt()
        val dy = buffer.getShort().toInt()
        val key = buffer.getShort().toInt()
        return Event(type, seq, tsMs, dx, dy, key)
    }

    /** 键码与 iOS 端 ControlProtocol.Key 保持一致。 */
    fun keyName(code: Int): String = when (code) {
        1 -> "W"
        2 -> "A"
        3 -> "S"
        4 -> "D"
        5 -> "Shift"
        6 -> "Ctrl"
        7 -> "Space"
        8 -> "R"
        else -> "未知($code)"
    }
}
