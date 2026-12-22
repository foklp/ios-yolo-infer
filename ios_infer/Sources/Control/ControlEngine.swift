import Foundation

/// 调试快照：只在 iPhone 面板显示，不进 CTRL 协议。
struct ControlDebug {
    /// 当前锁定的 trackId，-1 = 无目标。
    var trackId: Int = -1
    /// IMM 混合后的速度（px/s）。
    var vx: Double = 0
    var vy: Double = 0
    /// 本帧要消的误差 e（model px，目标点 − 当前视角）。
    var ex: Double = 0
    var ey: Double = 0
    /// 在线标定增益。
    var gHat: Double = 1
    /// 本帧实际发出的滑动量（320 空间 px）。
    var dx: Double = 0
    var dy: Double = 0
    /// Stationary 模式概率 μ0（越大说明越认定目标静止，前馈越弱）。
    var mu0: Double = 0
    /// 本帧使用的相机延迟帧数 D。
    var deadtimeFrames: Double = 0
    /// 累计已发出的视角位移 M（model px）。
    var mx: Double = 0
    var my: Double = 0
    /// 2-DOF PTOS 等效增益 kp_eff。
    var kpEff: Double = 0
    /// 本帧模型域控制量 u = kp_eff·e + ff（model px）。
    var ux: Double = 0
    var uy: Double = 0
    /// 本帧是否处于手动测试窗口内（离线回放要据此还原发送窗口）。
    var manualActive: Bool = false
}

/// 自瞄控制：ego-free 绝对坐标 + 3 模型 IMM + 2-DOF PTOS 增益 + 速度前馈。
///
/// 每收到一帧（推理完成后）在推理队列上调用一次 `evaluate`，结果随 TCP 9000 回包下发。
/// 参数由界面热改：`update` 只管存，下一帧就按新参数计算，不重载模型、不影响推理。
///
/// 坐标说明：
/// - 检测框是 ROI 相对坐标，准星一动所有框整体平移。直接拿去跟踪会把「准星动」
///   误判成「目标动」，所以这里维护 M（累计已发出的视角位移）把框换算到绝对坐标再跟踪。
/// - 画面上看到的这一帧是 D 帧前拍的，那之后发出的位移还没体现在框里，于是
///   M_capture = M − inflight(D) 才是这一帧对应的视角位置。
final class ControlEngine {
    static let shared = ControlEngine()

    /// 手动脉冲：连续发送关闭时，只有按下「手动测试」后的这个窗口内才回带位移。
    private static let manualWindowMs: Double = 120
    /// 换目标滞回：新目标必须比当前锁定目标近这么多像素才允许切换。
    private static let switchHysteresisPx: Double = 10
    /// 速度低于该值视为静止，不点亮「使用预测」位。
    private static let velocityEpsilon: Double = 2
    /// 在线标定 gHat 的合法区间与融合步长。
    private static let gainRange: ClosedRange<Double> = 0.05...10
    private static let gainBlend: Double = 0.05
    /// 参与标定的最小位移（|u_prev| > 2）。
    private static let calibrationMinStep: Double = 2
    /// 目标速度低于该值（px/s）才允许标定，否则它的自运动会被当成准星位移。
    private static let calibrationMaxSpeed: Double = 20
    /// 记账用的环形缓冲长度：只需要覆盖最大延迟帧数 4。
    private static let ringCapacity = 8

    private let lock = NSLock()
    private let defaults = UserDefaults.standard
    private let storageKey = "coresight.control.settings.v1"
    private let tracker = TargetTracker()
    /// 离线回放用的实例不落地参数，避免覆盖手机上的实战配置。
    private let persistsSettings: Bool

    private var settingsValue: ControlSettings

    // MARK: 锁定状态（按 trackId，不按检测下标）

    private var lockedTrackId: Int?
    private var lockedSinceMs: Double = 0

    // MARK: 在线标定

    /// gHat：滑 1px 准星在 320 空间实际移动的像素数，默认 1。
    private var gHat: Double = 1
    /// 最近若干帧的（发出的滑动量, 原始误差, trackId），按延迟对齐后做在线标定。
    private var calibrationHistory: [(stepX: Double, stepY: Double, rawX: Double, rawY: Double, trackId: Int)] = []

    // MARK: ego-free 记账

    /// M：累计已发出的视角位移（model px，浮点）。
    private var viewport: (x: Double, y: Double) = (0, 0)
    /// 最近若干帧发出的滑动量（swipe px），用来算 inflight(D)。
    private var emitted: [(x: Double, y: Double)] = []

    private var debugValue = ControlDebug()

    private var manualUntilMs: Double = 0

    init(persistsSettings: Bool = true) {
        self.persistsSettings = persistsSettings
        settingsValue = Self.loadSettings(defaults: defaults, key: storageKey)
    }

    // MARK: - 参数

    var settings: ControlSettings {
        lock.lock()
        defer { lock.unlock() }
        return settingsValue
    }

    /// 调试快照（trackId / 速度 / 误差 / gHat / μ0 / D / M / kp_eff / u）。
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
        // 只有影响目标身份的改动才清运行时状态，拖动增益时锁定不会丢。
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
        manualPulse(at: Date().timeIntervalSinceReferenceDate * 1000)
    }

    /// 指定时刻的手动脉冲：离线回放按日志里的 `manual` 位还原当时的窗口。
    func manualPulse(at nowMs: Double) {
        lock.lock()
        manualUntilMs = nowMs + Self.manualWindowMs
        lock.unlock()
    }

    /// 回放专用：把手动窗口直接对齐到日志里记录的 manual 位。
    ///
    /// 不能用「看到 manual=1 就补一次脉冲」：实战里窗口只在按键那一刻开启，
    /// 逐帧补脉冲会把窗口往后拖，回放就会比实战多发好几帧位移。
    func applyManualWindowForReplay(active: Bool, at nowMs: Double) {
        lock.lock()
        manualUntilMs = active ? nowMs + Self.manualWindowMs : 0
        lock.unlock()
    }

    /// 回放专用：gHat 是跨 session 累积的，回放要把它当作初始条件喂进来。
    func seedCalibrationForReplay(_ value: Double) {
        guard Self.gainRange.contains(value) else { return }
        lock.lock()
        gHat = value
        lock.unlock()
    }

    /// 重置在线标定：换游戏 / 换灵敏度后手动归零。
    func resetCalibration() {
        lock.lock()
        gHat = 1
        calibrationHistory.removeAll()
        lock.unlock()
    }

    /// 清跟踪、锁定与 ego-free 记账（不影响已标定的 gHat）。
    private func resetTracking() {
        tracker.reset()
        lockedTrackId = nil
        lockedSinceMs = 0
        calibrationHistory.removeAll()
        viewport = (0, 0)
        emitted.removeAll()
    }

    // MARK: - ego-free 记账

    /// 最近 D 帧发出的视角位移（model px）。D 可为小数：整数部分全算，小数部分按比例插值。
    private func inflight(frames: Double) -> (x: Double, y: Double) {
        guard frames > 0, !emitted.isEmpty else { return (0, 0) }
        let whole = min(Int(frames.rounded(.down)), emitted.count)
        var sumX = 0.0
        var sumY = 0.0
        for i in 0..<whole {
            let entry = emitted[emitted.count - 1 - i]
            sumX += entry.x
            sumY += entry.y
        }
        let fraction = frames - Double(whole)
        if fraction > 0, whole < emitted.count {
            let entry = emitted[emitted.count - 1 - whole]
            sumX += entry.x * fraction
            sumY += entry.y * fraction
        }
        // ring 存的是滑动 px，换算回 model px 才能和 M 相减。
        return (sumX * gHat, sumY * gHat)
    }

    /// 每帧都记一笔（没发位移就记 0），保证 ring 和帧号对齐。
    private func recordEmitted(_ x: Double, _ y: Double) {
        emitted.append((x, y))
        if emitted.count > Self.ringCapacity {
            emitted.removeFirst(emitted.count - Self.ringCapacity)
        }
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

        // 1) ego-free：这一帧画面拍的是 D 帧前的视角，先把之后发出的位移扣掉。
        let delayed = inflight(frames: s.deadtimeFrames)
        let captureX = viewport.x - delayed.x
        let captureY = viewport.y - delayed.y

        // 跟踪器每帧都跑：控制关闭时也保持轨迹连续，重新打开不会从零起跳。
        tracker.update(
            absolute(detections, offsetX: captureX, offsetY: captureY),
            nowMs: nowMs
        )
        // 锁定目标已被跟踪器淘汰（连续丢失超限）→ 松开。
        if let locked = lockedTrackId, tracker.track(id: locked) == nil {
            lockedTrackId = nil
        }

        let candidates = self.candidates(detections, settings: s)
        guard let target = pickTarget(from: candidates, settings: s, nowMs: nowMs) else {
            recordEmitted(0, 0)
            debugValue = ControlDebug(
                gHat: gHat,
                deadtimeFrames: s.deadtimeFrames,
                mx: viewport.x,
                my: viewport.y,
                manualActive: manualActive
            )
            // 目标丢了就不要跨帧配对标定，避免把两段不同时刻的数据硬算成增益。
            calibrationHistory.removeAll()
            return idle
        }

        // 2) 把 IMM 估计推到「现在 + lead」：这期间目标还会再走 H 帧。
        let horizon = s.deadtimeFrames + s.lead
        let horizonSeconds = horizon * TargetTracker.nominalFrameSeconds
        let absNowX = target.x + target.vx * horizonSeconds
        let absNowY = target.y + target.vy * horizonSeconds

        // 3) 要消的误差：目标绝对位置 − 当前视角位置（准星 + M）。
        var ex = absNowX - (crossX + viewport.x)
        var ey = absNowY - (crossY + viewport.y)
        if abs(ex) < s.deadzonePx { ex = 0 }
        if abs(ey) < s.deadzonePx { ey = 0 }

        // 4) 2-DOF PTOS 增益：小误差走 kp_lo（稳），大误差走 kp_hi（快）。
        let r2 = ex * ex + ey * ey
        let db2 = s.dbPx * s.dbPx
        let rAcq4 = s.rAcqPx * s.rAcqPx * s.rAcqPx * s.rAcqPx
        let gLo = r2 / (r2 + db2)
        let r4 = r2 * r2
        let gHi = r4 / (r4 + rAcq4)
        let kpEff = s.kpLo * gLo + (s.kpHi - s.kpLo) * gHi

        // 5) 速度前馈：静止模式越确定，前馈越弱（不会把噪声当成速度）。
        let stationaryGate = 1 - s.wStat * target.mu0
        let ffGain = (1 - kpEff) * s.kFF * stationaryGate
        let frameX = target.vx * TargetTracker.nominalFrameSeconds
        let frameY = target.vy * TargetTracker.nominalFrameSeconds
        let ux = kpEff * ex + ffGain * frameX
        let uy = kpEff * ey + ffGain * frameY

        // 6) 换成滑动量，并按向量幅值限幅（x/y 一起缩，方向不变）。
        var swipeX = ux / gHat
        var swipeY = uy / gHat
        let magnitude = (swipeX * swipeX + swipeY * swipeY).squareRoot()
        if magnitude > s.maxStepPx, magnitude > 0 {
            let scale = s.maxStepPx / magnitude
            swipeX *= scale
            swipeY *= scale
        }

        // 7) 发送窗口：总开关 +（连续发送 或 手动脉冲）。
        let windowOpen = s.controlEnabled && (s.continuousSend || manualActive)
        let outX = windowOpen ? swipeX : 0
        let outY = windowOpen ? swipeY : 0

        // 8) 在线标定 gHat：拿「原始误差的变化」除以「造成这次变化的那一笔位移」。
        //    位移要经过 D+1 帧才体现在画面上，所以要和 D 帧前那一笔配对，不能直接用上一帧。
        let centerX = (Double(target.box.x1) + Double(target.box.x2)) / 2
        let centerY = (Double(target.box.y1) + Double(target.box.y2)) / 2
        let rawX = centerX - crossX
        let rawY = centerY - crossY

        let lag = max(0, Int(s.deadtimeFrames.rounded()))
        // 标定测的是「滑 1px 准星动多少」，只有目标基本不动时右式才成立：
        // 目标自己在跑的话，误差变化里混着它自己的位移，会把增益越标越偏。
        let targetStill = abs(target.vx) < Self.calibrationMaxSpeed
            && abs(target.vy) < Self.calibrationMaxSpeed
        if targetStill, let prevRaw = calibrationHistory.last, lag < calibrationHistory.count {
            let step = calibrationHistory[calibrationHistory.count - 1 - lag]
            if prevRaw.trackId == target.trackId, step.trackId == target.trackId {
                let stepMagnitude = step.stepX * step.stepX + step.stepY * step.stepY
                if stepMagnitude > Self.calibrationMinStep * Self.calibrationMinStep {
                    let observed = ((prevRaw.rawX - rawX) * step.stepX
                        + (prevRaw.rawY - rawY) * step.stepY) / stepMagnitude
                    if observed.isFinite, Self.gainRange.contains(observed) {
                        let blended = (1 - Self.gainBlend) * gHat + Self.gainBlend * observed
                        gHat = min(max(blended, Self.gainRange.lowerBound), Self.gainRange.upperBound)
                    }
                }
            }
        }
        calibrationHistory.append((outX, outY, rawX, rawY, target.trackId))
        if calibrationHistory.count > Self.ringCapacity {
            calibrationHistory.removeFirst(calibrationHistory.count - Self.ringCapacity)
        }

        // 9) 记账：M 累加真正发出去的位移，ring 记一帧。
        viewport.x += gHat * outX
        viewport.y += gHat * outY
        recordEmitted(outX, outY)

        // 10) flags：总开关关闭时全清零。
        let moving = abs(target.vx) > Self.velocityEpsilon || abs(target.vy) > Self.velocityEpsilon
        var flags: UInt8 = 0
        if s.controlEnabled {
            flags |= ControlResult.Flag.controlEnabled
            flags |= ControlResult.Flag.hasTarget
            if s.lead > 0, moving { flags |= ControlResult.Flag.prediction }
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
            dy: outY,
            mu0: target.mu0,
            deadtimeFrames: s.deadtimeFrames,
            mx: viewport.x,
            my: viewport.y,
            kpEff: kpEff,
            ux: gHat * outX,
            uy: gHat * outY,
            manualActive: manualActive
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
        /// IMM 混合后的绝对位置（model px，已去掉准星自身位移）。
        let x: Double
        let y: Double
        let vx: Double
        let vy: Double
        /// Stationary 模式概率。
        let mu0: Double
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
            // 用原始 ROI 框做过滤与上屏，跟踪器的绝对坐标只用于速度/预测。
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
                    mu0: track.mu0,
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

    /// 候选到准星的距离：先把绝对位置换算回 ROI 坐标（减 M）再比。
    private func distance(_ c: Candidate, x: Double, y: Double) -> Double {
        let dx = c.x - viewport.x - x
        let dy = c.y - viewport.y - y
        return (dx * dx + dy * dy).squareRoot()
    }

    /// 把检测框从 ROI 坐标换算到 ego-free 绝对坐标（整体加上这一帧对应的视角位移）。
    private func absolute(_ detections: [Detection], offsetX: Double, offsetY: Double) -> [Detection] {
        guard offsetX != 0 || offsetY != 0 else { return detections }
        let ox = Float(offsetX)
        let oy = Float(offsetY)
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
        guard persistsSettings else { return }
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
        resetTracking()
        resetCalibration()
        return defaults
    }
}
