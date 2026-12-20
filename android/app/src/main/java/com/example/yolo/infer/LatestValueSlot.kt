package com.example.yolo.infer

/**
 * 容量为 1 的覆盖式槽位。
 * put 会返回被覆盖的旧值；take 会取走所有权，因此采集线程不会回收正在推理的帧。
 */
class LatestValueSlot<T> {
    private val monitor = Object()
    private var value: T? = null

    fun put(newValue: T): T? = synchronized(monitor) {
        val old = value
        value = newValue
        monitor.notifyAll()
        old
    }

    fun take(): T? = synchronized(monitor) {
        val result = value
        value = null
        result
    }

    fun awaitTake(timeoutMs: Long): T? = synchronized(monitor) {
        if (value == null) {
            try {
                monitor.wait(timeoutMs)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
        val result = value
        value = null
        result
    }

    fun clear(): T? = synchronized(monitor) {
        val result = value
        value = null
        result
    }
}
