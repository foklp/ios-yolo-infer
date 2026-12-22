import Foundation

/// One Euro 滤波：给检测中心去抖（needaimbot 实测值 min_cutoff 0.3 / beta 0.02）。
///
/// 目标静止时截止频率低（0.3Hz）→ 强去抖；目标一动，导数项把截止频率顶上去 → 跟得上。
struct OneEuroFilter {
    var minCutoff: Double = 0.3
    var beta: Double = 0.02
    var derivativeCutoff: Double = 1.0

    private var value: Double?
    private var derivative: Double = 0

    mutating func filter(_ x: Double, dt: Double) -> Double {
        guard let prev = value else {
            value = x
            return x
        }
        guard dt > 0 else { return prev }
        let raw = (x - prev) / dt
        derivative += Self.alpha(cutoff: derivativeCutoff, dt: dt) * (raw - derivative)
        let a = Self.alpha(cutoff: minCutoff + beta * abs(derivative), dt: dt)
        let filtered = a * x + (1 - a) * prev
        value = filtered
        return filtered
    }

    mutating func reset(to x: Double) {
        value = x
        derivative = 0
    }

    /// 一阶低通的平滑系数：alpha = 1 / (1 + τ/dt)，τ = 1/(2π·fc)。
    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * max(cutoff, 1e-3))
        return 1 / (1 + tau / dt)
    }
}

/// 单轴 3 模型 IMM：Stationary(v=0) / CV / Maneuver。
///
/// 每轴状态 `[p, v]`（model px、px/s），三个模型各自混合→预测→按似然更新，
/// 最后按模式概率 μ 混合出位置与速度。数值取自 needaimbot 的 aim_params.def。
struct AxisIMM {
    /// 标称帧间隔：一圈约 38ms（25.9fps），过程噪声按这个归一化。
    static let nominalFrameSeconds: Double = 0.038
    /// 三个模式的过程噪声（Stationary / CV / Maneuver）。
    static let processNoise: [Double] = [1.1e-4, 3.8e-4, 2.5]
    /// 马尔可夫自留概率，剩余概率均分给另外两个模式。
    static let stayProbability: [Double] = [0.9279, 0.9980, 0.5745]
    /// 测量噪声方差 R（σ≈4.2px）。
    static let measurementVariance: Double = 17.9
    /// 新目标 / 换目标时的模式概率。
    static let initialProbabilities: [Double] = [0.2, 0.4, 0.4]
    /// 初值速度方差（σ_v = 20px/s）。
    static let initialVelocityVariance: Double = 400

    private var position = [Double](repeating: 0, count: 3)
    private var velocity = [Double](repeating: 0, count: 3)
    /// 每个模型 2x2 协方差，行优先 `[pp, pv, vp, vv]`。
    private var covariance = [[Double]](repeating: [0, 0, 0, 0], count: 3)
    /// 模式概率 μ。
    private(set) var mu: [Double] = AxisIMM.initialProbabilities

    init(measurement: Double) {
        reinit(measurement: measurement)
    }

    /// μ 混合后的位置。
    var estimatedPosition: Double {
        var sum = 0.0
        for i in 0..<3 { sum += mu[i] * position[i] }
        return sum
    }

    /// μ 混合后的速度。
    var estimatedVelocity: Double {
        var sum = 0.0
        for i in 0..<3 { sum += mu[i] * velocity[i] }
        return sum
    }

    /// Stationary 模式的概率（调试显示 + 前馈门控用）。
    var stationaryProbability: Double { mu[0] }

    /// 新目标 / 换目标 / 跳变后重来：位置取测量、速度清零、模式概率回到初值。
    mutating func reinit(measurement: Double) {
        for i in 0..<3 {
            position[i] = measurement
            velocity[i] = 0
            covariance[i] = [Self.measurementVariance, 0, 0, Self.initialVelocityVariance]
        }
        mu = Self.initialProbabilities
    }

    /// 交互式多模型的一步预测：先按马尔可夫概率混合，再各自外推。
    mutating func predict(dtSeconds: Double) {
        let dt = max(dtSeconds, 0)
        let dtFrames = min(max(dt / Self.nominalFrameSeconds, 0.2), 4)

        // 1) 模式转移：c_j = Σ_i p(i→j)·μ_i
        var prior = [Double](repeating: 0, count: 3)
        for i in 0..<3 {
            let shared = (1 - Self.stayProbability[i]) / 2
            for j in 0..<3 {
                prior[j] += (i == j ? Self.stayProbability[i] : shared) * mu[i]
            }
        }

        // 2) 混合初值：μ_{i|j} = p(i→j)·μ_i / c_j，连同协方差一起混合
        var mixedPosition = [Double](repeating: 0, count: 3)
        var mixedVelocity = [Double](repeating: 0, count: 3)
        var mixedCovariance = [[Double]](repeating: [0, 0, 0, 0], count: 3)
        for j in 0..<3 {
            var weights = [Double](repeating: 0, count: 3)
            if prior[j] > 1e-12 {
                for i in 0..<3 {
                    let transition = i == j ? Self.stayProbability[i] : (1 - Self.stayProbability[i]) / 2
                    weights[i] = transition * mu[i] / prior[j]
                }
            } else {
                weights[j] = 1
            }

            var mp = 0.0
            var mv = 0.0
            for i in 0..<3 {
                mp += weights[i] * position[i]
                mv += weights[i] * velocity[i]
            }
            var cov = [Double](repeating: 0, count: 4)
            for i in 0..<3 {
                let dp = position[i] - mp
                let dv = velocity[i] - mv
                cov[0] += weights[i] * (covariance[i][0] + dp * dp)
                cov[1] += weights[i] * (covariance[i][1] + dp * dv)
                cov[2] += weights[i] * (covariance[i][2] + dv * dp)
                cov[3] += weights[i] * (covariance[i][3] + dv * dv)
            }
            mixedPosition[j] = mp
            mixedVelocity[j] = mv
            mixedCovariance[j] = cov
        }
        position = mixedPosition
        velocity = mixedVelocity
        covariance = mixedCovariance
        mu = prior

        // 3) 各模型独立外推
        for j in 0..<3 {
            let q = Self.processNoise[j] * dtFrames
            if j == 0 {
                // Stationary：速度恒为 0，位置原地不动。
                velocity[j] = 0
                covariance[j] = [covariance[j][0] + q, 0, 0, q]
            } else {
                // CV / Maneuver：F = [[1, dt], [0, 1]]，差别只在 Q。
                position[j] += velocity[j] * dt
                let p = covariance[j]
                covariance[j] = [
                    p[0] + dt * (p[1] + p[2]) + dt * dt * p[3] + q,
                    p[1] + dt * p[3],
                    p[2] + dt * p[3],
                    p[3] + q,
                ]
            }
        }
    }

    /// 观测量为一维位置。`velocityScale` 用来临时压低速度增益（部位翻转 / 大新息）。
    @discardableResult
    mutating func update(measurement: Double, velocityScale: Double) -> Double {
        let innovation = measurement - estimatedPosition
        var logLikelihood = [Double](repeating: -Double.infinity, count: 3)

        for j in 0..<3 {
            let s = covariance[j][0] + Self.measurementVariance
            guard s > 1e-9 else { continue }
            let y = measurement - position[j]
            let kp = min(covariance[j][0] / s, 1)
            let kv = (covariance[j][2] / s) * velocityScale
            position[j] += kp * y
            velocity[j] += kv * y

            let p = covariance[j]
            covariance[j] = [
                p[0] * (1 - kp),
                p[1] * (1 - kp),
                p[2] - kv * p[0],
                p[3] - kv * p[1],
            ]
            logLikelihood[j] = -0.5 * (y * y / s) - 0.5 * log(2 * Double.pi * s)
        }

        // 按似然修正模式概率：μ_j = c_j·L_j / Σ c_i·L_i
        let peak = logLikelihood.max() ?? 0
        var weights = [Double](repeating: 0, count: 3)
        var total = 0.0
        for j in 0..<3 {
            weights[j] = mu[j] * exp(logLikelihood[j] - peak)
            total += weights[j]
        }
        if total > 1e-12 {
            for j in 0..<3 { mu[j] = weights[j] / total }
        }
        return innovation
    }
}

/// 单个跟踪目标：坐标是 ego-free 的「绝对」坐标（model px），不是 ROI 坐标。
struct Track {
    /// 跟踪器内部自增 id，选目标/锁定都按它，不受检测框排序影响。
    let id: Int
    /// 混合后的绝对位置。
    var x: Double
    var y: Double
    /// 混合后的速度（px/s）。
    var vx: Double
    var vy: Double
    /// Stationary 模式概率（两轴平均），调试与前馈门控用。
    var mu0: Double = 0
    /// 连续未匹配帧数。
    var missed: Int
    /// 累计匹配次数。
    var hits: Int
    /// 本帧关联到的检测下标（回包 detections 的下标），-1 = 本帧未匹配。
    var detectionIndex: Int
    /// 本帧关联到的原始检测框，用于类别/置信度过滤与 IoU 关联。
    var detection: Detection?

    fileprivate var filterX: AxisIMM
    fileprivate var filterY: AxisIMM
    fileprivate var euroX: OneEuroFilter
    fileprivate var euroY: OneEuroFilter
    fileprivate var lastClassId: Int

    /// 本帧是否有检测框匹配上。
    var matched: Bool { detectionIndex >= 0 }

    /// 把两轴 IMM 的混合结果同步到对外的位置/速度字段。
    fileprivate mutating func syncEstimate() {
        x = filterX.estimatedPosition
        y = filterY.estimatedPosition
        vx = filterX.estimatedVelocity
        vy = filterY.estimatedVelocity
        mu0 = (filterX.stationaryProbability + filterY.stationaryProbability) / 2
    }
}

/// 3 模型 IMM 跟踪器（ego-free 绝对坐标）。
///
/// 每帧由 `ControlEngine.evaluate` 调用一次 `update`，传入的是把「自己已发出的视角位移」
/// 补回去之后的绝对坐标，因此准星移动不会被误判成目标移动。只服务于自瞄内部：
/// 输出稳定的 trackId、位置与速度，不参与 CTRL 协议。
final class TargetTracker {
    /// 标称帧间隔（秒），控制律与跟踪共用。
    static let nominalFrameSeconds = AxisIMM.nominalFrameSeconds

    /// 关联门限：预测位置中心距 < 60px，或与上一帧框 IoU > 0.3。
    private static let gateDistance: Double = 60
    private static let gateIoU: Float = 0.3
    /// 丢 3 帧内保留轨迹（coast 用预测位置），第 4 帧删除。
    private static let maxMissed = 3
    /// 跳变守卫：新息超过该值视为目标瞬移，重初始化并清零速度。
    private static let reinitInnovation: Double = 35.9
    /// 大新息时速度增益衰减半径。
    private static let velocityDampRadius: Double = 16

    private(set) var tracks: [Track] = []

    private var nextID = 1
    private var lastTimeMs: Double?

    /// 按 id 查 track（锁定目标是否还活着）。
    func track(id: Int) -> Track? {
        tracks.first { $0.id == id }
    }

    /// 清空所有轨迹；id 继续自增，避免与历史锁定 id 撞车。
    func reset() {
        tracks.removeAll()
        lastTimeMs = nil
    }

    /// 每帧调用：预测 → 关联 → 更新 / 新建 / 淘汰。`detections` 必须是绝对坐标。
    func update(_ detections: [Detection], nowMs: Double) {
        let dt = lastTimeMs.map { min(max((nowMs - $0) / 1000, 0.001), 0.25) }
            ?? Self.nominalFrameSeconds
        lastTimeMs = nowMs

        // 1) 预测：三个模型各自混合 + 外推
        for i in tracks.indices {
            tracks[i].detectionIndex = -1
            tracks[i].filterX.predict(dtSeconds: dt)
            tracks[i].filterY.predict(dtSeconds: dt)
            tracks[i].syncEstimate()
        }

        // 2) 关联：预测位置 gating，贪心从近到远配对
        var pairs: [(track: Int, detection: Int, distance: Double)] = []
        for (ti, track) in tracks.enumerated() {
            for (di, detection) in detections.enumerated() {
                let cx = (Double(detection.x1) + Double(detection.x2)) / 2
                let cy = (Double(detection.y1) + Double(detection.y2)) / 2
                let distance = ((cx - track.x) * (cx - track.x) + (cy - track.y) * (cy - track.y)).squareRoot()
                let overlap = track.detection.map { detection.iou($0) } ?? 0
                if distance < Self.gateDistance || overlap > Self.gateIoU {
                    pairs.append((ti, di, distance))
                }
            }
        }
        pairs.sort { $0.distance < $1.distance }

        var usedTracks = Set<Int>()
        var usedDetections = Set<Int>()
        for pair in pairs {
            guard !usedTracks.contains(pair.track), !usedDetections.contains(pair.detection) else { continue }
            usedTracks.insert(pair.track)
            usedDetections.insert(pair.detection)
            Self.measure(&tracks[pair.track], with: detections[pair.detection], index: pair.detection, dt: dt)
        }

        // 3) 没匹配上的 track 记丢失，超过上限删除
        for i in tracks.indices where tracks[i].detectionIndex < 0 {
            tracks[i].missed += 1
            tracks[i].detection = nil
        }
        tracks.removeAll { $0.missed > Self.maxMissed }

        // 4) 剩余检测建新 track（速度从 0 起）
        for (di, detection) in detections.enumerated() where !usedDetections.contains(di) {
            tracks.append(Self.makeTrack(id: nextID, detection: detection, index: di))
            nextID += 1
        }
    }

    // MARK: - 量测更新

    private static func measure(_ track: inout Track, with detection: Detection, index: Int, dt: Double) {
        let zx = Double(detection.x1 + detection.x2) / 2
        let zy = Double(detection.y1 + detection.y2) / 2

        // 跳变守卫用原始量测判：One Euro 会把大跳变抹成一段假斜坡，必须先判后滤。
        let jumpX = zx - track.filterX.estimatedPosition
        let jumpY = zy - track.filterY.estimatedPosition
        let jump = (jumpX * jumpX + jumpY * jumpY).squareRoot()

        if jump > Self.reinitInnovation {
            // 目标瞬移（换人 / 丢帧后重现）：重初始化、速度清零、滤波器重新起步。
            track.euroX.reset(to: zx)
            track.euroY.reset(to: zy)
            track.filterX.reinit(measurement: zx)
            track.filterY.reinit(measurement: zy)
        } else {
            // 其余情况先用 One Euro 把检测中心的单帧抖动滤掉，再进 Kalman。
            let fx = track.euroX.filter(zx, dt: dt)
            let fy = track.euroY.filter(zy, dt: dt)
            let dx = fx - track.filterX.estimatedPosition
            let dy = fy - track.filterY.estimatedPosition
            let innovation = (dx * dx + dy * dy).squareRoot()

            // head↔body 翻转的那帧不更新速度，避免把换部位当成目标位移。
            let flipped = detection.classId != track.lastClassId
            let r = Self.velocityDampRadius
            let velocityScale = flipped ? 0 : r * r / (r * r + innovation * innovation)
            track.filterX.update(measurement: fx, velocityScale: velocityScale)
            track.filterY.update(measurement: fy, velocityScale: velocityScale)
        }

        track.lastClassId = detection.classId
        track.syncEstimate()
        track.detectionIndex = index
        track.detection = detection
        track.missed = 0
        track.hits += 1
    }

    private static func makeTrack(id: Int, detection: Detection, index: Int) -> Track {
        let cx = Double(detection.x1 + detection.x2) / 2
        let cy = Double(detection.y1 + detection.y2) / 2
        var euroX = OneEuroFilter()
        var euroY = OneEuroFilter()
        euroX.reset(to: cx)
        euroY.reset(to: cy)
        return Track(
            id: id,
            x: cx,
            y: cy,
            vx: 0,
            vy: 0,
            mu0: AxisIMM.initialProbabilities[0],
            missed: 0,
            hits: 1,
            detectionIndex: index,
            detection: detection,
            filterX: AxisIMM(measurement: cx),
            filterY: AxisIMM(measurement: cy),
            euroX: euroX,
            euroY: euroY,
            lastClassId: detection.classId
        )
    }
}
