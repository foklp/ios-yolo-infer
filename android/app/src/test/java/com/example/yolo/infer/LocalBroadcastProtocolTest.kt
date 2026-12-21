package com.example.yolo.infer

import org.junit.Assert.assertEquals
import org.junit.Test
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.nio.ByteBuffer
import java.nio.ByteOrder

class LocalBroadcastProtocolTest {
    @Test
    fun mapsRoiToScreenAndSortsByDistanceThenConfidence() {
        val roi = Roi.aroundCrosshair(1080, 2400)
        val detections = listOf(
            IosProtocol.Detection(100f, 100f, 140f, 140f, 0.9f, 1), // 离准星较远
            IosProtocol.Detection(150f, 150f, 170f, 170f, 0.7f, 2), // 最近
            IosProtocol.Detection(100f, 100f, 140f, 140f, 0.95f, 3) // 同距离时置信度高优先
        )
        val targets = LocalBroadcastProtocol.mapAndSort(
            detections, roi, 1080, 2400, 540, 1200
        )
        assertEquals(listOf(2, 3, 1), targets.map { it.classId })

        // 第一个目标：320 空间 (150,150)-(170,170)，加 ROI 后再缩放到半分辨率。
        assertEquals(265f, targets[0].x1, 0.001f)
        assertEquals(595f, targets[0].y1, 0.001f)
        assertEquals(270f, targets[0].cx, 0.001f)
        assertEquals(600f, targets[0].cy, 0.001f)
    }

    @Test
    fun encodesLittleEndianHeaderAndTarget() {
        val target = LocalBroadcastProtocol.Target(
            1f, 2f, 30f, 40f, 15.5f, 21f, 0.75f, 7, 0f
        )
        val bytes = LocalBroadcastProtocol.encode(0x0102030405060708L, listOf(target))
        assertEquals(44, bytes.size)

        val buffer = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        val magic = ByteArray(4).also { buffer.get(it) }
        assertEquals("YOLO", String(magic, Charsets.US_ASCII))
        assertEquals(0x0102030405060708L, buffer.long)
        assertEquals(1, buffer.short.toInt())
        assertEquals(1f, buffer.float, 0.0001f)
        assertEquals(2f, buffer.float, 0.0001f)
        assertEquals(30f, buffer.float, 0.0001f)
        assertEquals(40f, buffer.float, 0.0001f)
        assertEquals(15.5f, buffer.float, 0.0001f)
        assertEquals(21f, buffer.float, 0.0001f)
        assertEquals(0.75f, buffer.float, 0.0001f)
        assertEquals(7, buffer.short.toInt())
        assertEquals(0, buffer.remaining())
    }

    @Test
    fun emptyPacketHasZeroCount() {
        val bytes = LocalBroadcastProtocol.encodeEmpty(123)
        assertEquals(14, bytes.size)
        assertEquals(0, ByteBuffer.wrap(bytes, 12, 2).order(ByteOrder.LITTLE_ENDIAN).short.toInt())
    }

    @Test
    fun loopbackReceivesResultThenTimeoutEmptyPacket() {
        val receiver = DatagramSocket(0, InetAddress.getByName(LocalBroadcastProtocol.HOST)).apply {
            soTimeout = 2_000
        }
        val broadcaster = LocalUdpBroadcaster(port = receiver.localPort)
        try {
            broadcaster.start()
            val target = LocalBroadcastProtocol.Target(
                1f, 2f, 3f, 4f, 2f, 3f, 0.8f, 5, 0f
            )
            broadcaster.submit(456L, listOf(target))

            val result = receive(receiver)
            assertEquals(LocalBroadcastProtocol.HEADER_SIZE + LocalBroadcastProtocol.TARGET_SIZE, result.size)
            val resultBuffer = ByteBuffer.wrap(result).order(ByteOrder.LITTLE_ENDIAN)
            assertEquals(456L, resultBuffer.getLong(4))
            assertEquals(1, resultBuffer.getShort(12).toInt())

            val empty = receive(receiver)
            assertEquals(LocalBroadcastProtocol.HEADER_SIZE, empty.size)
            val emptyBuffer = ByteBuffer.wrap(empty).order(ByteOrder.LITTLE_ENDIAN)
            assertEquals(0, emptyBuffer.getShort(12).toInt())
        } finally {
            broadcaster.stop()
            receiver.close()
        }
    }

    private fun receive(receiver: DatagramSocket): ByteArray {
        val packet = DatagramPacket(ByteArray(512), 512)
        receiver.receive(packet)
        return packet.data.copyOf(packet.length)
    }
}
