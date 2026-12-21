import Foundation

/// 目标选择 + 准星位移计算。
///
/// 每收到一帧（推理完成后）在推理队列上调用一次 `evaluate`，结果随 TCP 9000 回包下发。
/// 参数由界面热改：`update` 只管存，下一帧就按新参数计算，不重载模型、不影响推理。
final class ControlEngine {
    static let shared = ControlEngine()

    /// 手动脉冲：连续发送关闭时，只有按下「手动测试」后的这个窗口内才回带位移。
    private static let manualWindowMs: Double = 120

    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private let storageKey = "coresight.control.settings.v1"

    private var settingsValue: ControlSettings

    private static let referencePx: Double = 160

    /// 平滑状态：上一帧限幅、平滑后的位移。
    private var smoothed = (x: 0.0, y: 0.0)
    /// 只保留上一帧当前目标的中心，预测时还必须匹配目标 index。
    private var lastCenter: (index: Int, x: Double, y: Double)?

    /// 最近邻锁定状态；lastSwitchMs 只在换目标时更新。
    private var lockedIndex: Int?
    private var lastSwitchMs: Double = 0

    private var manualUntilMs: Double = 0

    init() {
        settingsValue = Self.loadSettings(defaults: defaults, key: storageKey)
    }

    // MARK: - 参数

    var settings: ControlSettings {
        lock.lock()
        defer { lock.unlock() }
        return settingsValue
    }

    /// 保存并立即生效。
    func update(_ newValue: ControlSettings) {
        let clean = newValue.sanitized()
        lock.lock()
        let old = settingsValue
        guard clean != old else {
            lock.unlock()
            return
        }
        settingsValue = clean
        // 只有影响目标身份的改动才清运行时状态，拖动 kp/死区时锁定不会丢。
        if clean.targetMode != old.targetMode
            || clean.aimPart != old.aimPart
            || clean.crosshairX != old.crosshairX
            || clean.crosshairY != old.crosshairY
            || clean.controlEnabled != old.controlEnabled
            || clean.lockEnabled != old.lockEnabled {
            resetInternalState()
        }
        lock.unlock()
        persist(clean)
    }

    var classFilterEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return settingsValue.classFilterEnabled
    }

    /// 手动测试：开一个短窗口，让接下来的回包带上当前算出的位移。
    func manualPulse() {
        lock.lock()
        manualUntilMs = Date().timeIntervalSinceReferenceDate * 1000 + Self.manualWindowMs
        lock.unlock()
    }

    private func resetInternalState() {
        smoothed = (0, 0)
        lastCenter = nil
        lockedIndex = nil
        lastSwitchMs = 0
    }

    // MARK: - 计算

    /// 每帧选出目标并计算控制位移；无目标或发送窗口关闭时 dx/dy 为 0。
    func evaluate(detections: [Detection]) -> ControlResult {
        evaluate(
            detections: detections,
            nowMs: Date().timeIntervalSinceReferenceDate * 1000
        )
    }

    /// 独立传入毫秒时间，保证选目标、锁定保持和预测都使用同一帧的 now。
    func evaluate(detections: [Detection], nowMs: Double) -> ControlResult {
        lock.lock()
        let s = settingsValue
        let prevSmoothed = smoothed
        let prevCenter = lastCenter
        let prevLockedIndex = lockedIndex
        let prevLastSwitchMs = lastSwitchMs
        let manualActive = nowMs < manualUntilMs
        lock.unlock()

        let crossX = s.crosshairX
        let crossY = s.crosshairY
        let idle = ControlResult.idle(
            crosshairX: Float(crossX),
            crosshairY: Float(crossY),
            controlEnabled: s.controlEnabled
        )
        let enabledClasses = s.classFilterEnabled ? ClassFilterStore.shared.enabledIDs : nil
        let candidates = self.candidates(detections, settings: s, enabledClasses: enabledClasses)
        guard !candidates.isEmpty else { return idle }

        // 1) 选目标。最近邻锁定严格按回包 detections 中的 index 保持。
        var picked: Candidate?
        var nextLockedIndex = prevLockedIndex
        var nextLastSwitchMs = prevLastSwitchMs
        switch s.targetMode {
        case .nearestCrosshair:
            picked = nearest(candidates, toX: crossX, y: crossY)
        case .highestConfidence:
            picked = candidates.max { $0.det.score < $1.det.score }
        case .nearestNeighborLock:
            if s.lockEnabled,
               let index = prevLockedIndex,
               nowMs - prevLastSwitchMs < Double(s.lockHoldMs),
               let held = candidates.first(where: { $0.index == index }),
               distance(held, x: crossX, y: crossY) < s.maxSwitchDistancePx {
                picked = held
            } else {
                picked = nearest(candidates, toX: crossX, y: crossY)
            }
            if let target = picked, nextLockedIndex != target.index {
                nextLockedIndex = target.index
                nextLastSwitchMs = nowMs
            }
        }
        guard let target = picked else { return idle }

        // 2) 目标中心与同 index 的帧间预测。
        var px = target.cx
        var py = target.cy
        var usedPrediction = false
        if s.predictionEnabled,
           let prev = prevCenter,
           prev.index == target.index {
            px += (target.cx - prev.x) * s.predictionGain
            py += (target.cy - prev.y) * s.predictionGain
            usedPrediction = true
        }

        // 3) 误差（目标点 - 准星）与逐轴死区。
        var ex = px - crossX
        var ey = py - crossY
        if abs(ex) < s.deadzonePx { ex = 0 }
        if abs(ey) < s.deadzonePx { ey = 0 }

        // 4) 归一化加速度曲线 + P 控制；gamma = 1 时严格退化为 kp * e。
        func shaped(_ e: Double) -> Double {
            guard e != 0 else { return 0 }
            let magnitude = pow(abs(e), s.accelExponent)
                / pow(Self.referencePx, s.accelExponent - 1)
                * s.kp
            return e < 0 ? -magnitude : magnitude
        }

        // 5) 逐轴限幅，6) 平滑/阻尼；不额外取整，保留协议 f32 精度。
        let limitedX = min(max(shaped(ex), -s.maxStepPx), s.maxStepPx)
        let limitedY = min(max(shaped(ey), -s.maxStepPx), s.maxStepPx)
        let alpha = 1 - s.smoothing
        let stepX = prevSmoothed.x * s.smoothing + limitedX * alpha
        let stepY = prevSmoothed.y * s.smoothing + limitedY * alpha

        // 连续发送关闭时，仅手动测试窗口允许本包携带非零位移。
        let windowOpen = s.controlEnabled && (s.continuousSend || manualActive)
        let outX = windowOpen ? stepX : 0
        let outY = windowOpen ? stepY : 0

        lock.lock()
        lastCenter = (target.index, target.cx, target.cy)
        smoothed = (stepX, stepY)
        if s.targetMode == .nearestNeighborLock {
            lockedIndex = nextLockedIndex
            lastSwitchMs = nextLastSwitchMs
        } else {
            lockedIndex = nil
            lastSwitchMs = 0
        }
        lock.unlock()

        // 总开关关闭时保留目标信息便于上屏，但 flags 必须全部清零。
        var flags: UInt8 = 0
        if s.controlEnabled {
            flags |= ControlResult.Flag.controlEnabled
            flags |= ControlResult.Flag.hasTarget
            if usedPrediction { flags |= ControlResult.Flag.prediction }
            if s.targetMode == .nearestNeighborLock, s.lockEnabled {
                flags |= ControlResult.Flag.locked
            }
            if outX != 0 || outY != 0 { flags |= ControlResult.Flag.displacement }
        }

        return ControlResult(
            flags: flags,
            targetIndex: Int32(target.index),
            cx: Float(target.cx),
            cy: Float(target.cy),
            dx: Float(outX),
            dy: Float(outY),
            crosshairX: Float(crossX),
            crosshairY: Float(crossY)
        )
    }

    // MARK: - 候选

    private struct Candidate {
        let index: Int
        let det: Detection
        let cx: Double
        let cy: Double
    }

    private func candidates(
        _ detections: [Detection],
        settings s: ControlSettings,
        enabledClasses: Set<Int>?
    ) -> [Candidate] {
        let minScore = Float(s.minConfidence)
        var filtered: [Candidate] = []
        filtered.reserveCapacity(detections.count)
        for (i, det) in detections.enumerated() {
            if let enabledClasses, !enabledClasses.contains(det.classId) { continue }
            guard det.score >= minScore, det.width >= 8, det.height >= 8 else { continue }
            filtered.append(
                Candidate(
                    index: i,
                    det: det,
                    cx: (Double(det.x1) + Double(det.x2)) / 2,
                    cy: (Double(det.y1) + Double(det.y2)) / 2
                )
            )
        }

        switch s.aimPart {
        case .head:
            return filtered.filter { $0.det.classId == 1 }
        case .body:
            return filtered.filter { $0.det.classId == 0 }
        case .both:
            let heads = filtered.filter { $0.det.classId == 1 }
            return heads.isEmpty ? filtered.filter { $0.det.classId == 0 } : heads
        }
    }

    private func nearest(_ list: [Candidate], toX x: Double, y: Double) -> Candidate? {
        var best: Candidate?
        var bestDistance = Double.greatestFiniteMagnitude
        for c in list {
            let d = distance(c, x: x, y: y)
            if d < bestDistance {
                bestDistance = d
                best = c
            }
        }
        return best
    }

    private func distance(_ c: Candidate, x: Double, y: Double) -> Double {
        let dx = c.cx - x
        let dy = c.cy - y
        return (dx * dx + dy * dy).squareRoot()
    }

    // MARK: - 持久化 / 导入导出

    private static func loadSettings(defaults: UserDefaults, key: String) -> ControlSettings {
        guard let data = defaults.data(forKey: key),
              let decoded = try? JSONDecoder().decode(ControlSettings.self, from: data) else {
            return ControlSettings()
        }
        return decoded.sanitized()
    }

    private func persist(_ value: ControlSettings) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// 导出为格式化 JSON，便于备份/换机。
    func exportJSON() -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(settings)) ?? Data("{}".utf8)
    }

    /// 导入 JSON；缺字段回落到默认值，越界值自动夹紧。返回生效后的参数。
    func importJSON(_ data: Data) throws -> ControlSettings {
        let decoded = try JSONDecoder().decode(ControlSettings.self, from: data)
        let clean = decoded.sanitized()
        update(clean)
        return clean
    }

    /// 恢复默认。
    func resetToDefaults() -> ControlSettings {
        let defaults = ControlSettings()
        update(defaults)
        return defaults
    }
}
