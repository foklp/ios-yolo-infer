package com.example.yolo.infer

import java.util.Locale

enum class PayloadMode(val label: String, val wireFormat: Int, val jpegQuality: Int) {
    JPEG70("JPEG70", IosProtocol.FMT_JPEG, 70),
    JPEG80("JPEG80", IosProtocol.FMT_JPEG, 80),
    RGB565("RGB565", IosProtocol.FMT_RGB565, 0),
    RGB888("RGB888", IosProtocol.FMT_RGB888, 0)
}

/** 自动模式逐项采集真实 capture->response 延迟，样本足够后切换到均值最小项。 */
class PayloadBenchmark(private val samplesPerMode: Int = 6) {
    private val modes = PayloadMode.entries
    private val sumsMs = DoubleArray(modes.size)
    private val counts = IntArray(modes.size)
    private var auto = true
    private var completed = false
    private var currentIndex = 0
    private var current = modes[0]

    @Synchronized
    fun select(selection: PayloadMode?) {
        auto = selection == null
        completed = false
        current = selection ?: modes[0]
        currentIndex = current.ordinal
        sumsMs.fill(0.0)
        counts.fill(0)
    }

    @Synchronized
    fun currentMode(): PayloadMode = current

    @Synchronized
    fun record(mode: PayloadMode, captureToResponseMs: Double) {
        if (captureToResponseMs.isFinite() && captureToResponseMs >= 0) {
            sumsMs[mode.ordinal] += captureToResponseMs
            counts[mode.ordinal]++
        }
        if (!auto || completed || mode != current) return
        if (counts[currentIndex] < samplesPerMode) return

        if (currentIndex < modes.lastIndex) {
            currentIndex++
            current = modes[currentIndex]
        } else {
            var best = 0
            for (i in modes.indices) {
                if (counts[i] == 0) continue
                if (counts[best] == 0 || sumsMs[i] / counts[i] < sumsMs[best] / counts[best]) best = i
            }
            currentIndex = best
            current = modes[best]
            completed = true
        }
    }

    @Synchronized
    fun summary(): String {
        val prefix = if (auto && !completed) "AUTO测试" else "AUTO→${current.label}"
        val values = modes.joinToString(" ") { mode ->
            val avg = if (counts[mode.ordinal] > 0) {
                String.format(Locale.US, "%.1f", sumsMs[mode.ordinal] / counts[mode.ordinal])
            } else "-"
            "${mode.label}=$avg"
        }
        return "$prefix | $values ms"
    }
}
