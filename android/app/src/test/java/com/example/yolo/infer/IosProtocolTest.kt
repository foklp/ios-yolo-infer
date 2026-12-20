package com.example.yolo.infer

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.nio.ByteBuffer
import java.nio.ByteOrder

class IosProtocolTest {

    @Test
    fun encodeRequestMatchesWireFormat() {
        val payload = byteArrayOf(0xFF.toByte(), 0xD8.toByte()) +
            ByteArray(1000) { 0x07 } +
            byteArrayOf(0xFF.toByte(), 0xD9.toByte())
        val body = IosProtocol.encodeRequest(
            seq = 42,
            tsMs = 1_766_000_000_123L,
            width = 320,
            height = 320,
            fmt = IosProtocol.FMT_JPEG,
            payload = payload
        )

        assertEquals(25 + payload.size, body.size)
        assertEquals("YOLO", String(body.copyOfRange(0, 4), Charsets.US_ASCII))

        val buf = ByteBuffer.wrap(body).order(ByteOrder.LITTLE_ENDIAN)
        buf.position(4)
        assertEquals(42, buf.int)
        assertEquals(1_766_000_000_123L, buf.long)
        assertEquals(320.toShort(), buf.short)
        assertEquals(320.toShort(), buf.short)
        assertEquals(IosProtocol.FMT_JPEG.toByte(), buf.get())
        assertEquals(payload.size, buf.int)
        val rest = ByteArray(payload.size)
        buf.get(rest)
        assertArrayEquals(payload, rest)

        // 小端字节序检查：len=1004 -> EC 03 00 00
        assertEquals(0xEC, body[21].toInt() and 0xFF)
        assertEquals(0x03, body[22].toInt() and 0xFF)
        assertEquals(0x00, body[23].toInt() and 0xFF)
        assertEquals(0x00, body[24].toInt() and 0xFF)
    }

    @Test
    fun decodeResponseParsesHeaderAndDetections() {
        val buf = ByteBuffer.allocate(IosProtocol.RESP_HEADER_SIZE + 2 * IosProtocol.DETECTION_SIZE)
            .order(ByteOrder.LITTLE_ENDIAN)
        buf.put("RESP".toByteArray(Charsets.US_ASCII))
        buf.putInt(42)
        buf.putLong(1_766_000_000_123L)
        buf.putInt(37)
        buf.putShort(2)
        // 检测 1
        buf.putFloat(1.5f); buf.putFloat(2.5f); buf.putFloat(30.5f); buf.putFloat(40.5f)
        buf.putFloat(0.9f); buf.putFloat(3f)
        // 检测 2
        buf.putFloat(10f); buf.putFloat(10f); buf.putFloat(20f); buf.putFloat(20f)
        buf.putFloat(0.5f); buf.putFloat(7f)

        val resp = IosProtocol.decodeResponse(buf.array())
        assertEquals(42, resp.seq)
        assertEquals(1_766_000_000_123L, resp.tsMs)
        assertEquals(37, resp.inferMs)
        assertEquals(2, resp.detections.size)
        assertEquals(30.5f, resp.detections[0].x2, 0.0001f)
        assertEquals(7, resp.detections[1].classId)
    }

    @Test(expected = IllegalArgumentException::class)
    fun decodeResponseRejectsBadMagic() {
        val bad = ByteArray(IosProtocol.RESP_HEADER_SIZE)
        "NOPE".toByteArray(Charsets.US_ASCII).copyInto(bad, 0)
        IosProtocol.decodeResponse(bad)
    }

    @Test(expected = IllegalArgumentException::class)
    fun decodeResponseRejectsTruncated() {
        IosProtocol.decodeResponse(ByteArray(10))
    }

    @Test
    fun echoPayloadIsOneKilobyte() {
        val payload = IosProtocol.encodeEchoPayload()
        assertEquals(1024, payload.size)
        assertTrue(String(payload.copyOfRange(0, 4), Charsets.US_ASCII) == "YOLO")
    }

    @Test
    fun roiMaps320SpaceBackToSourceImage() {
        val roi = Roi.centerSquare(640, 480)
        assertEquals(80, roi.left)
        assertEquals(0, roi.top)
        assertEquals(480, roi.width)
        assertEquals(480, roi.height)

        // 320 空间的左上角 -> ROI 左上角
        assertEquals(80f, roi.mapX(0f), 0.001f)
        assertEquals(0f, roi.mapY(0f), 0.001f)
        // 320 空间的右下角 -> 原图 ROI 右下角
        assertEquals(560f, roi.mapX(320f), 0.001f)
        assertEquals(480f, roi.mapY(320f), 0.001f)

        val rect = roi.mapRect(80f, 80f, 240f, 240f)
        assertArrayEquals(floatArrayOf(200f, 120f, 440f, 360f), rect, 0.001f)
    }
}
