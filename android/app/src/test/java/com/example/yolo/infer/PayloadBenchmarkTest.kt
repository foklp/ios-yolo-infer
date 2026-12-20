package com.example.yolo.infer

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class PayloadBenchmarkTest {
    @Test
    fun autoBenchmarkVisitsAllModesAndSelectsLowestLatency() {
        val benchmark = PayloadBenchmark(samplesPerMode = 2)
        benchmark.select(null)
        assertEquals(PayloadMode.JPEG70, benchmark.currentMode())

        val latencies = mapOf(
            PayloadMode.JPEG70 to 100.0,
            PayloadMode.JPEG80 to 110.0,
            PayloadMode.RGB565 to 85.0,
            PayloadMode.RGB888 to 90.0
        )
        for (expected in PayloadMode.entries) {
            assertEquals(expected, benchmark.currentMode())
            repeat(2) { benchmark.record(expected, latencies.getValue(expected)) }
        }

        assertEquals(PayloadMode.RGB565, benchmark.currentMode())
        assertTrue(benchmark.summary().contains("AUTO→RGB565"))
    }

    @Test
    fun forcedModeNeverCycles() {
        val benchmark = PayloadBenchmark(samplesPerMode = 1)
        benchmark.select(PayloadMode.JPEG80)
        repeat(10) { benchmark.record(PayloadMode.JPEG80, 50.0) }
        assertEquals(PayloadMode.JPEG80, benchmark.currentMode())
    }
}
