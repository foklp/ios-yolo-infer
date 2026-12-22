import Foundation

/// 调试快照：只在 iPhone 面板显示，不进 CTRL 协议。
struct ControlDebug {
    /// 当前锁定的 trackId，-1 = 无目标。
    var trackId: Int = -1
    /// Kalman 估计速度（px/s）。
    var vx: Double = 0
    var vy: Double = 0
    /// 本帧误差（预测点 − 准星）。
    var ex: Double = 0
    var ey: Double = 0
    /// 在线标定增益。
    var gHat: Double = 1
    /// 本帧实际发出的位移。
    var dx: Double = 0
    var dy: Double = 0
}

/// 自瞄控制：Kalman 跟踪 → trackId 锁定 → 延迟预测 → deadbeat 增益控制。
///
/// 每收到一帧（推理完成后）在推理队列上调用一次 `evaluate`，结果随 TCP 9000 回包下发。
/// 参数由界面热改：`update` 只管存，下一帧就按新参数计算，不重载模型、不影响推理。
final class ControlEngine {
    static let shared = ControlEngine()

    /// 手动脉冲：连续发送关闭时，只有按下「手动测试」后的这个窗口内才回带位移。
    private static let manualWindowMs: Double = 120
    /// 换目标滞回：新目标必须比当前锁定目标近这么多像素才允许切换。
    private static let switchHysteresisPx: Double = 10
    /// 速度低于该值视为静止，不点亮「使用预测」位。
    private static let velocityEpsilon: Double = 0.5
    /// 在线标定 gHat 的合法区间与融合步长。
    private static let gainRange: ClosedRange<Double> = 0.05...10
    private static let gainBlend: Double = 0.05
    /// 参与标定的最小位移（|u_prev| > 2）。
    private static let calibrationMinStep: Double = 2

    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private let storageKey = "coresight.control.settings.v1"
    private let tracker = TargetTracker()

    private var settingsValue: ControlSettings

    // MARK: 锁定状态（按 trackId，不按检测下标）

    private var lockedTrackId: Int?
    private var lockedSinceMs: Double = 0

    // MARK: 在线标定

    /// gHat：滑 1px 准星在 320 空间实际移动的像素数，默认 1。
    private var gHat: Double = 1
    /// 上一帧实际发出的位移与同一 trackId 的原始测量误差。
    private var calibrationStep: (x: Double, y: Double)?
    private var calibrationError: (x: Double, y: Double)?
    private var calibrationTrackId: Int?

    // MARK: D 项

    private var previousError: (x: Double, y: Double)?
    private var previousErrorTrackId: Int?

    /// 准星累计位移估计（按 gHat·u 累加）。
    ///
    /// 检测框是 ROI 相对坐标：准星一动，所有框都会整体平移。直接把 ROI 坐标喂给
    /// Kalman，会把“准星动”误判成“目标在跑”，下一帧就会过冲抖动。
    /// 这里把框换算到「世界」坐标系（加上准星位移）再做跟踪，输出时再减回去。
    private var egoOffset: (x: Double, y: Double) = (0, 0)

    private var debugValue = ControlDebug()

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

    /// 调试快照（trackId / 速度 / 误差 / gHat）。
    var debug: ControlDebug {
        lock.lock()
        defer { lock.unlock() }
        return debugValue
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
            || clean.lockEnabled != old.lockEnabled
            || clean.classFilterEnabled != old.classFilterEnabled
            || clean.minConfidence != old.minConfidence {
            resetTracking()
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

    /// 重置在线标定：换游戏 / 换灵敏度后手动归零。
    func resetCalibration() {
        lock.lock()
        gHat = 1
        calibrationStep = nil
        calibrationError = nil
        calibrationTrackId = nil
        lock.unlock()
    }

    /// 清跟踪与锁定状态（不影响已标定的 gHat）。
    private func resetTracking() {
        tracker.reset()
        lockedTrackId = nil
        lockedSinceMs = 0
        previousError = nil
        previousErrorTrackId = nil
        calibrationStep = nil
        calibrationError = nil
        calibrationTrackId = nil
        egoOffset = (0, 0)
    }

    // MARK: - 计算

    /// 每帧选出目标并计算控制位移；无目标或发送窗口关闭时 dx/dy 为 0。
    func evaluate(detections: [Detection]) -> ControlResult {
        evaluate(
            detections: detections,
            nowMs: Date().timeIntervalSinceReferenceDate * 1000
        )
    }

    /// 独立传入毫秒时间，保证跟踪、锁定保持与预测都使用同一帧的 now。
    func evaluate(detections: [Detection], nowMs: Double) -> ControlResult {
        lock.lock()
        defer { lock.unlock() }

        let s = settingsValue
        let crossX = s.crosshairX
        let crossY = s.crosshairY
        let manualActive = nowMs < manualUntilMs
        let idle = ControlResult.idle(
            crosshairX: Float(crossX),
            crosshairY: Float(crossY),
            controlEnabled: s.controlEnabled
        )

        // 跟踪器每帧都跑：控制关闭时也保持轨迹连续，重新打开不会从零起跳。
        // 喂进去的是「世界」坐标（ROI 坐标 + 准星累计位移），输出时再减回 ROI 坐标。
        tracker.update(translated(detections), nowMs: nowMs)
        // 锁定目标已被跟踪器淘汰（连续丢失超限）→ 松开。
        if let locked = lockedTrackId, tracker.track(id: locked) == nil {
            lockedTrackId = nil
        }

        let candidates = self.candidates(detections, settings: s)
        guard let target = pickTarget(from: candidates, settings: s, nowMs: nowMs) else {
            debugValue = ControlDebug(gHat: gHat)
            previousError = nil
            previousErrorTrackId = nil
            // 目标丢了就不要跨帧配对标定，避免把两段不同时刻的数据硬算成增益。
            calibrationStep = nil
            calibrationError = nil
            calibrationTrackId = nil
            return idle
        }

        // 1) 延迟预测：按跟踪速度把目标点前推 leadMs，再减回准星位移，得到 ROI 坐标。
        let lead = s.leadMs > 0 ? Double(s.leadMs) / 1000 : 0
        let predX = target.x + target.vx * lead - egoOffset.x
        let predY = target.y + target.vy * lead - egoOffset.y
        let moving = abs(target.vx) > Self.velocityEpsilon || abs(target.vy) > Self.velocityEpsilon
        let usedPrediction = lead > 0 && moving

        // 2) 误差（预测点 − 准星）+ 逐轴死区。
        var ex = predX - crossX
        var ey = predY - crossY
        if abs(ex) < s.deadzonePx { ex = 0 }
        if abs(ey) < s.deadzonePx { ey = 0 }

        // 3) deadbeat 控制律：u = kp·e / gHat，可选 D 项 u += kd·(e − e_prev)。
        var ux = s.kp * ex / gHat
        var uy = s.kp * ey / gHat
        if s.kd > 0, previousErrorTrackId == target.trackId, let prev = previousError {
            ux += s.kd * (ex - prev.x)
            uy += s.kd * (ey - prev.y)
        }
        // 4) 逐轴限幅。
        ux = min(max(ux, -s.maxStepPx), s.maxStepPx)
        uy = min(max(uy, -s.maxStepPx), s.maxStepPx)

        // 5) 发送窗口：总开关 +（连续发送 或 手动脉冲）。
        let windowOpen = s.controlEnabled && (s.continuousSend || manualActive)
        let outX = windowOpen ? ux : 0
        let outY = windowOpen ? uy : 0

        // 6) 在线标定 gHat：用上一帧实际发出的位移与原始测量误差（目标中心 − 准星）。
        let centerX = (Double(target.box.x1) + Double(target.box.x2)) / 2
        let centerY = (Double(target.box.y1) + Double(target.box.y2)) / 2
        let rawX = centerX - crossX
        let rawY = centerY - crossY

        if calibrationTrackId == target.trackId,
           let step = calibrationStep,
           let prevRaw = calibrationError {
            let magnitude = step.x * step.x + step.y * step.y
            if magnitude > Self.calibrationMinStep * Self.calibrationMinStep {
                let observed = ((prevRaw.x - rawX) * step.x + (prevRaw.y - rawY) * step.y) / magnitude
                if observed.isFinite, Self.gainRange.contains(observed) {
                    let blended = (1 - Self.gainBlend) * gHat + Self.gainBlend * observed
                    gHat = min(max(blended, Self.gainRange.lowerBound), Self.gainRange.upperBound)
                }
            }
        }
        calibrationStep = (outX, outY)
        calibrationError = (rawX, rawY)
        calibrationTrackId = target.trackId

        // 7) 累加准星位移估计，供下一帧把 ROI 坐标换算到世界坐标。
        egoOffset.x += gHat * outX
        egoOffset.y += gHat * outY

        previousError = (ex, ey)
        previousErrorTrackId = target.trackId

        // 8) flags：总开关关闭时全清零。
        var flags: UInt8 = 0
        if s.controlEnabled {
            flags |= ControlResult.Flag.controlEnabled
            flags |= ControlResult.Flag.hasTarget
            if usedPrediction { flags |= ControlResult.Flag.prediction }
            if s.lockEnabled, lockedTrackId == target.trackId { flags |= ControlResult.Flag.locked }
            if outX != 0 || outY != 0 { flags |= ControlResult.Flag.displacement }
        }

        debugValue = ControlDebug(
            trackId: target.trackId,
            vx: target.vx,
            vy: target.vy,
            ex: ex,
            ey: ey,
            gHat: gHat,
            dx: outX,
            dy: outY
        )

        return ControlResult(
            flags: flags,
            targetIndex: Int32(target.detectionIndex),
            cx: Float(centerX),
            cy: Float(centerY),
            dx: Float(outX),
            dy: Float(outY),
            crosshairX: Float(crossX),
            crosshairY: Float(crossY)
        )
    }

    // MARK: - 候选

    /// 一个可锁定的候选：跟踪 id + 对应的检测下标 + 滤波后的位置速度。
    private struct Candidate {
        let trackId: Int
        let detectionIndex: Int
        let box: Detection
        /// 跟踪器滤波后的中心（预测点在此基础上按 leadMs 前推）。
        let x: Double
        let y: Double
        let vx: Double
        let vy: Double
        let score: Float
    }

    /// 候选 = 本帧匹配上 + 类目/置信度/最小框过滤 + 部位筛选。
    private func candidates(_ detections: [Detection], settings s: ControlSettings) -> [Candidate] {
        let enabledClasses = s.classFilterEnabled ? ClassFilterStore.shared.enabledIDs : nil
        let minScore = Float(s.minConfidence)

        var list: [Candidate] = []
        list.reserveCapacity(tracker.tracks.count)
        for track in tracker.tracks where track.matched {
            guard track.detectionIndex >= 0, track.detectionIndex < detections.count else { continue }
            // 用原始 ROI 框做过滤与上屏，跟踪器的世界坐标只用于速度/预测。
            let box = detections[track.detectionIndex]
            if let enabledClasses, !enabledClasses.contains(box.classId) { continue }
            guard box.score >= minScore, box.width >= 8, box.height >= 8 else { continue }
            list.append(
                Candidate(
                    trackId: track.id,
                    detectionIndex: track.detectionIndex,
                    box: box,
                    x: track.x,
                    y: track.y,
                    vx: track.vx,
                    vy: track.vy,
                    score: box.score
                )
            )
        }

        switch s.aimPart {
        case .head:
            return list.filter { $0.box.classId == 1 }
        case .body:
            return list.filter { $0.box.classId == 0 }
        case .both:
            let heads = list.filter { $0.box.classId == 1 }
            return heads.isEmpty ? list.filter { $0.box.classId == 0 } : heads
        }
    }

    /// 选目标：优先维持已锁 trackId，只有更优（再近 10px）才换；保持时间内不换。
    private func pickTarget(
        from candidates: [Candidate],
        settings s: ControlSettings,
        nowMs: Double
    ) -> Candidate? {
        guard !candidates.isEmpty else { return nil }

        func best() -> Candidate? {
            switch s.targetMode {
            case .nearestCrosshair, .nearestNeighborLock:
                return candidates.min {
                    distance($0, x: s.crosshairX, y: s.crosshairY) < distance($1, x: s.crosshairX, y: s.crosshairY)
                }
            case .highestConfidence:
                return candidates.max { $0.score < $1.score }
            }
        }

        // 关闭锁定保持：每帧按模式重选。
        guard s.lockEnabled, let locked = lockedTrackId else {
            lockedTrackId = nil
            let picked = best()
            commitLock(picked, settings: s, nowMs: nowMs)
            return picked
        }

        // 锁定目标本帧没匹配上：保持 lockHoldMs 等它回来，超时才重选。
        guard let current = candidates.first(where: { $0.trackId == locked }) else {
            guard nowMs - lockedSinceMs >= Double(s.lockHoldMs) else { return nil }
            let picked = best()
            commitLock(picked, settings: s, nowMs: nowMs)
            return picked
        }

        // 超出最大切换距离：视为跟丢，重新选。
        let currentDistance = distance(current, x: s.crosshairX, y: s.crosshairY)
        if currentDistance >= s.maxSwitchDistancePx {
            let picked = best()
            commitLock(picked, settings: s, nowMs: nowMs)
            return picked
        }

        // 保持时间内不换目标。
        if nowMs - lockedSinceMs < Double(s.lockHoldMs) {
            return current
        }

        // 保持时间外：只有明显更近才换（滞回，避免两个框之间来回跳）。
        if let better = best(),
           better.trackId != current.trackId,
           distance(better, x: s.crosshairX, y: s.crosshairY) < currentDistance - Self.switchHysteresisPx {
            commitLock(better, settings: s, nowMs: nowMs)
            return better
        }
        return current
    }

    private func commitLock(_ target: Candidate?, settings s: ControlSettings, nowMs: Double) {
        guard s.lockEnabled, let target else {
            lockedTrackId = nil
            return
        }
        if lockedTrackId != target.trackId {
            lockedTrackId = target.trackId
            lockedSinceMs = nowMs
        }
    }

    private func distance(_ c: Candidate, x: Double, y: Double) -> Double {
        let dx = c.x - egoOffset.x - x
        let dy = c.y - egoOffset.y - y
        return (dx * dx + dy * dy).squareRoot()
    }

    /// 把检测框从 ROI 坐标换算到世界坐标（整体加上准星累计位移）。
    private func translated(_ detections: [Detection]) -> [Detection] {
        guard egoOffset.x != 0 || egoOffset.y != 0 else { return detections }
        let ox = Float(egoOffset.x)
        let oy = Float(egoOffset.y)
        return detections.map { det in
            var moved = det
            moved.x1 += ox
            moved.y1 += oy
            moved.x2 += ox
            moved.y2 += oy
            return moved
        }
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
        resetCalibration()
        return defaults
    }
}
