package com.example.yolo.infer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.ServerSocket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.concurrent.thread

class IosInferClientEchoTest {

    @Test
    fun echoSendsOneKilobyteAndValidatesResponse() {
        val server = ServerSocket(0)
        val port = server.localPort

        var seenFmt = -1
        var seenPayloadLen = -1
        var seenW = -1
        var seenH = -1
        var seenSeq = -1

        val serverThread = thread(start = true) {
            server.accept().use { sock ->
                val inp = DataInputStream(sock.getInputStream())
                val out = DataOutputStream(sock.getOutputStream())

                val len = inp.readInt()
                val body = ByteArray(len)
                inp.readFully(body)

                val buf = ByteBuffer.wrap(body).order(ByteOrder.LITTLE_ENDIAN)
                val magic = ByteArray(4).also { buf.get(it) }
                assertEquals("YOLO", String(magic, Charsets.US_ASCII))
                seenSeq = buf.int
                val tsMs = buf.long
                seenW = buf.short.toInt()
                seenH = buf.short.toInt()
                seenFmt = buf.get().toInt()
                seenPayloadLen = buf.int

                val resp = ByteBuffer.allocate(IosProtocol.RESP_HEADER_SIZE)
                    .order(ByteOrder.LITTLE_ENDIAN)
                resp.put("RESP".toByteArray(Charsets.US_ASCII))
                resp.putInt(seenSeq)
                resp.putLong(tsMs)
                resp.putInt(0)
                resp.putShort(0)

                out.writeInt(resp.capacity())
                out.write(resp.array())
                out.flush()
            }
        }

        val client = IosInferClient(host = "127.0.0.1", port = port)
        try {
            val result = client.echo()
            assertNotNull("Echo 应成功，lastError=${client.lastError}", result)
            assertEquals(1, result!!.seq)
            assertTrue(result.rttMs >= 0)
            assertTrue(client.isConnected())

            assertEquals(1, seenSeq)
            assertEquals(320, seenW)
            assertEquals(320, seenH)
            assertEquals(IosProtocol.FMT_ECHO, seenFmt)
            assertEquals(1024, seenPayloadLen)
        } finally {
            client.close()
            server.close()
            serverThread.join(2000)
        }
    }

    @Test
    fun echoFailsFastWhenServerUnreachable() {
        val server = ServerSocket(0)
        val port = server.localPort
        server.close()

        val client = IosInferClient(host = "127.0.0.1", port = port)
        val result = client.echo()
        assertEquals(null, result)
        assertNotNull(client.lastError)
        assertTrue(client.lastError!!.startsWith("连接"))
    }
}
