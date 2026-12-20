package com.example.yolo.infer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Test

class RealtimePipelineTest {

    @Test
    fun crosshairRoiIsExactly320AndClampedAtEdges() {
        val center = Roi.aroundCrosshair(1080, 2400)
        assertEquals(Roi(380, 1040, 320, 320), center)

        val topLeft = Roi.aroundCrosshair(1080, 2400, 0f, 0f)
        assertEquals(Roi(0, 0, 320, 320), topLeft)

        val bottomRight = Roi.aroundCrosshair(1080, 2400, 1080f, 2400f)
        assertEquals(Roi(760, 2080, 320, 320), bottomRight)

        // 320 空间检测框直接加回屏幕 ROI 偏移；这里缩放系数为 1。
        val rect = center.mapRect(10f, 20f, 110f, 220f)
        assertEquals(390f, rect[0], 0.001f)
        assertEquals(1060f, rect[1], 0.001f)
        assertEquals(490f, rect[2], 0.001f)
        assertEquals(1260f, rect[3], 0.001f)
    }

    @Test
    fun latestSlotOverwritesWithoutQueuing() {
        val slot = LatestValueSlot<String>()
        assertNull(slot.put("frame-1"))
        assertEquals("frame-1", slot.put("frame-2"))
        assertEquals("frame-2", slot.put("frame-3"))
        assertEquals("frame-3", slot.take())
        assertNull(slot.take())
    }

    @Test
    fun takenFrameKeepsOwnershipWhileNewFrameArrives() {
        val first = Any()
        val second = Any()
        val third = Any()
        val slot = LatestValueSlot<Any>()

        slot.put(first)
        assertSame(first, slot.take())
        // 工作线程持有 first 时，采集线程只能覆盖槽位里的 second/third。
        assertNull(slot.put(second))
        assertSame(second, slot.put(third))
        assertSame(third, slot.take())
        assertNull(slot.take())
    }
}
