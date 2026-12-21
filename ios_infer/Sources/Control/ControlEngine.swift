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

    /// 平滑状态：上一帧实际计算出的位移（未四舍五入）。
    private var smoothed = (x: 0.0, y: 0.0)
    /// 上一帧被选中的目标中心，用于预测补偿。
    private var lastCenter: (x: Double, y: Double, t: TimeInterval)?
    /// 最近一次成功选出目标的时刻，超过 timeoutMs 没目标就清锁定状态。
    private var lastTargetTime: TimeInterval = 0

    /// 锁定保持状态。
    private var lockedCenter: (x: Double, y: Double)?
    private var lockedClass: Int?
    private var lockedSeen: TimeInterval = 0

    private var manualUntil: TimeInterval = 0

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
            || clean.controlEnabled != old.controlEnabled {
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
        manualUntil = Date().timeIntervalSinceReferenceDate + Self.manualWindowMs / 1000
        lock.unlock()
    }

    private func resetInternalState() {
        smoothed = (0, 0)
        lastCenter = nil
        lastTargetTime = 0
        lockedCenter = nil
        lockedClass = nil
        lockedSeen = 0
    }

    // MARK: - 计算

    /// 选出目标并算出准星到目标的位移。无目标/控制关闭时返回全 0 的安全结果。
    func evaluate(detections: [Detection]) -> ControlResult {
        let now = Date().timeIntervalSinceReferenceDate

        lock.lock()
        let s = settingsValue
        let prevSmoothed = smoothed
        let prevCenter = lastCenter
        let prevLockedCenter = lockedCenter
        let prevLockedClass = lockedClass
        let prevLockedSeen = lockedSeen
        let prevTargetTime = lastTargetTime
        let manualActive = now < manualUntil
        lock.unlock()

        let crossX = s.crosshairX
        let crossY = s.crosshairY
        let idle = ControlResult.idle(
            crosshairX: Float(crossX),
            crosshairY: Float(crossY),
            controlEnabled: s.controlEnabled
        )

        // 目标消失超过超时阈值：锁定与平滑全部作废，避免重新出现时"瞬移"。
        var targetExpired = false
        if prevTargetTime > 0, (now - prevTargetTime) * 1000 > Double(s.timeoutMs) {
            targetExpired = true
        }

        let candidates = self.candidates(detections, settings: s)
        guard !candidates.isEmpty else {
            lock.lock()
            resetInternalState()
            lock.unlock()
            return idle
        }

        // 1) 选目标
        var picked: Candidate?
        var keptLock = false

        if s.targetMode == .nearestNeighborLock,
           s.lockEnabled,
           !targetExpired,
           let lockCenter = prevLockedCenter,
           let lockClass = prevLockedClass,
           (now - prevLockedSeen) * 1000 <= Double(s.lockHoldMs),
           let held = nearest(candidates, toX: lockCenter.x, y: lockCenter.y, classId: lockClass),
           distance(held, x: lockCenter.x, y: lockCenter.y) <= s.maxSwitchDistancePx {
            // 保持锁定：同一类目、离上一帧中心不超过最大切换距离。
            picked = held
            keptLock = true
        } else {
            switch s.targetMode {
            case .nearestCrosshair, .nearestNeighborLock:
                picked = nearest(candidates, toX: crossX, y: crossY, classId: nil)
            case .highestConfidence:
                picked = candidates.max { $0.det.score < $1.det.score }
            }
        }

        guard let target = picked else {
            lock.lock()
            resetInternalState()
            lock.unlock()
            return idle
        }

        // 2) 锁定状态维护
        var isLocked = keptLock
        var nextLockedCenter = prevLockedCenter
        var nextLockedClass = prevLockedClass
        var nextLockedSeen = prevLockedSeen
        if s.targetMode == .nearestNeighborLock, s.lockEnabled {
            if !keptLock {
                nextLockedCenter = (target.cx, target.cy)
                nextLockedClass = target.det.classId
                isLocked = true
            }
            nextLockedSeen = now
        } else {
            nextLockedCenter = nil
            nextLockedClass = nil
        }

        // 3) 误差（准星 - 目标中心）
        var ex = crossX - target.cx
        var ey = crossY - target.cy

        // 4) 预测补偿（默认关闭）
        var usedPrediction = false
        if s.predictionEnabled, let prev = prevCenter {
            let dt = now - prev.t
            if dt > 0.002, dt < 0.3 {
                let lead = s.predictionGain * 0.05 // 50ms 前瞻
                ex += (target.cx - prev.x) / dt * lead
                ey += (target.cy - prev.y) / dt * lead
                usedPrediction = true
            }
        }

        // 5) 死区
        if abs(ex) < s.deadzonePx { ex = 0 }
        if abs(ey) < s.deadzonePx { ey = 0 }

        // 6) 加速度曲线 + 比例系数
        let half = Double(InputSizeStore.shared.value) / 2
        func shaped(_ v: Double) -> Double {
            guard v != 0 else { return 0 }
            let ratio = min(abs(v) / half, 1)
            let magnitude = pow(ratio, s.accelExponent) * half
            return v < 0 ? -magnitude : magnitude
        }
        var stepX = shaped(ex) * s.kp
        var stepY = shaped(ey) * s.kp

        // 7) 单帧限幅
        stepX = min(max(stepX, -s.maxStepPx), s.maxStepPx)
        stepY = min(max(stepY, -s.maxStepPx), s.maxStepPx)

        // 8) 平滑/阻尼
        var nextSmoothedX = prevSmoothed.x
        var nextSmoothedY = prevSmoothed.y
        if stepX == 0, stepY == 0 {
            nextSmoothedX = 0
            nextSmoothedY = 0
        } else {
            let alpha = 1 - s.smoothing
            nextSmoothedX = prevSmoothed.x * s.smoothing + stepX * alpha
            nextSmoothedY = prevSmoothed.y * s.smoothing + stepY * alpha
            // 四舍五入到 0.1 像素，避免浮点噪声让 Android 端白跑一次触摸。
            stepX = (nextSmoothedX * 10).rounded() / 10
            stepY = (nextSmoothedY * 10).rounded() / 10
        }

        // 9) 发送窗口：总开关 + （连续发送 或 手动脉冲）
        let windowOpen = s.controlEnabled && (s.continuousSend || manualActive)
        var outX = stepX
        var outY = stepY
        if !windowOpen || targetExpired {
            outX = 0
            outY = 0
        }

        // 10) 状态落盘
        lock.lock()
        lastCenter = (target.cx, target.cy, now)
        lastTargetTime = now
        smoothed = (nextSmoothedX, nextSmoothedY)
        lockedCenter = nextLockedCenter
        lockedClass = nextLockedClass
        lockedSeen = nextLockedSeen
        lock.unlock()

        var flags: UInt8 = 0
        if s.controlEnabled { flags |= ControlResult.Flag.controlEnabled }
        flags |= ControlResult.Flag.hasTarget
        if usedPrediction { flags |= ControlResult.Flag.prediction }
        if isLocked { flags |= ControlResult.Flag.locked }
        if outX != 0 || outY != 0 { flags |= ControlResult.Flag.displacement }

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

    private func candidates(_ detections: [Detection], settings s: ControlSettings) -> [Candidate] {
        let minScore = Float(s.minConfidence)
        let allowed = s.aimPart.allowedClassIDs
        var out: [Candidate] = []
        out.reserveCapacity(detections.count)
        for (i, det) in detections.enumerated() {
            guard det.score >= minScore else { continue }
            if let allowed, !allowed.contains(det.classId) { continue }
            out.append(
                Candidate(
                    index: i,
                    det: det,
                    cx: (Double(det.x1) + Double(det.x2)) / 2,
                    cy: (Double(det.y1) + Double(det.y2)) / 2
                )
            )
        }
        return out
    }

    private func nearest(_ list: [Candidate], toX x: Double, y: Double, classId: Int?) -> Candidate? {
        var best: Candidate?
        var bestDistance = Double.greatestFiniteMagnitude
        for c in list {
            if let classId, c.det.classId != classId { continue }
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
