import Foundation

/// 目标选择模式。
enum TargetMode: String, Codable, CaseIterable, Identifiable {
    /// 离准星最近的框。
    case nearestCrosshair
    /// 置信度最高的框。
    case highestConfidence
    /// 最近邻锁定：先选最近，再在保持时间内维持同一个目标。
    case nearestNeighborLock

    var id: String { rawValue }

    var title: String {
        switch self {
        case .nearestCrosshair: return "最近准星"
        case .highestConfidence: return "最高置信度"
        case .nearestNeighborLock: return "最近邻锁定"
        }
    }
}

/// 允许锁定的部位。
enum AimPart: String, Codable, CaseIterable, Identifiable {
    case head
    case body
    case both

    var id: String { rawValue }

    var title: String {
        switch self {
        case .head: return "只锁头"
        case .body: return "只锁身"
        case .both: return "头+身"
        }
    }

    /// 只锁头/只锁身时对 class_id 的硬性限制；`.both` 不再额外限制，
    /// 由类目过滤决定哪些类目可选（默认只有 0 身、1 头被勾选）。
    var allowedClassIDs: Set<Int>? {
        switch self {
        case .head: return [1]
        case .body: return [0]
        case .both: return nil
        }
    }
}

/// 控制参数。全部持久化、运行中修改立即生效（下一帧就按新参数算）。
struct ControlSettings: Codable, Equatable {
    // MARK: 开关
    /// 控制总开关：默认关闭，关闭时只回原始检测框，dx/dy 恒为 0。
    var controlEnabled = false
    /// 连续发送：关闭时只在「手动测试」的短窗口内回带位移。
    var continuousSend = false
    /// 类目过滤总开关：关闭后回包/上屏/选目标都使用模型全部类目（便于排查漏检）。
    var classFilterEnabled = true
    /// 锁定保持开关（仅最近邻锁定模式生效）。
    var lockEnabled = true
    /// 预测补偿开关，默认关闭。
    var predictionEnabled = false

    // MARK: 目标
    var targetMode: TargetMode = .nearestCrosshair
    var aimPart: AimPart = .both
    /// 准星在 320 ROI 内的位置，默认正中心。
    var crosshairX: Double = 160
    var crosshairY: Double = 160

    // MARK: 位移计算
    /// 比例系数：位移 = 误差 * kp。
    var kp: Double = 0.6
    /// 死区（像素）：误差绝对值小于该值不产生位移。
    var deadzonePx: Double = 3
    /// 单帧最大位移限幅（像素，逐轴）。
    var maxStepPx: Double = 48
    /// 平滑/阻尼系数 0~0.95：越大越平滑、越滞后；0 = 不平滑。
    var smoothing: Double = 0.35
    /// 加速度曲线指数：1 = 线性；>1 小误差更细腻；<1 更激进的近距离加速。
    var accelExponent: Double = 1.0
    /// 最低置信度：低于该值的框不参与选目标（不影响回包里的框）。
    var minConfidence: Double = 0.35
    /// 控制超时阈值（毫秒）：两帧间隔超过该值视为断流，位移归零。
    var timeoutMs: Int = 150
    /// 预测补偿系数。
    var predictionGain: Double = 0.4

    // MARK: 锁定
    /// 锁定保持时间（毫秒）。
    var lockHoldMs: Int = 300
    /// 锁定目标的最大关联/切换距离（像素）。
    var maxSwitchDistancePx: Double = 90

    // MARK: - 取值范围（UI 与导入校验共用）

    enum Limits {
        static let kp = 0.05...1.5
        static let deadzone = 0.0...40.0
        static let maxStep = 4.0...320.0
        static let smoothing = 0.0...0.95
        static let accel = 0.5...2.5
        static let minConfidence = 0.0...0.95
        static let predictionGain = 0.0...2.0
        static let lockHold = 50...2000
        static let switchDistance = 10.0...320.0
        /// 准星坐标：按最大支持边长（416）留足，UI 再按当前边长收窄。
        static let crosshair = 0.0...416.0
        static let timeoutOptions = [100, 150, 200]
    }

    /// 把任意来源（JSON 导入 / 旧版本存储）的值夹到合法区间。
    func sanitized() -> ControlSettings {
        var s = self
        s.kp = s.kp.clamped(Limits.kp)
        s.deadzonePx = s.deadzonePx.clamped(Limits.deadzone)
        s.maxStepPx = s.maxStepPx.clamped(Limits.maxStep)
        s.smoothing = s.smoothing.clamped(Limits.smoothing)
        s.accelExponent = s.accelExponent.clamped(Limits.accel)
        s.minConfidence = s.minConfidence.clamped(Limits.minConfidence)
        s.predictionGain = s.predictionGain.clamped(Limits.predictionGain)
        s.lockHoldMs = min(max(s.lockHoldMs, Limits.lockHold.lowerBound), Limits.lockHold.upperBound)
        s.maxSwitchDistancePx = s.maxSwitchDistancePx.clamped(Limits.switchDistance)
        s.crosshairX = s.crosshairX.clamped(Limits.crosshair)
        s.crosshairY = s.crosshairY.clamped(Limits.crosshair)
        if !Limits.timeoutOptions.contains(s.timeoutMs) {
            s.timeoutMs = 150
        }
        return s
    }

    /// 设置项摘要，用于调试区显示。
    var summary: String {
        "\(targetMode.title) · \(aimPart.title) · kp \(String(format: "%.2f", kp)) · 死区 \(Int(deadzonePx))px"
    }
}

// MARK: - 容错解码（旧配置/手改 JSON 缺字段也能导入）

extension ControlSettings {
    enum CodingKeys: String, CodingKey {
        case controlEnabled, continuousSend, classFilterEnabled, lockEnabled, predictionEnabled
        case targetMode, aimPart, crosshairX, crosshairY
        case kp, deadzonePx, maxStepPx, smoothing, accelExponent, minConfidence, timeoutMs, predictionGain
        case lockHoldMs, maxSwitchDistancePx
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = ControlSettings()

        // 每个字段都容错：缺字段、类型不符、老版本配置一律回落到默认值。
        func bool(_ key: CodingKeys, _ def: Bool) -> Bool {
            (try? c.decode(Bool.self, forKey: key)) ?? def
        }
        func number(_ key: CodingKeys, _ def: Double) -> Double {
            (try? c.decode(Double.self, forKey: key)) ?? def
        }
        func int(_ key: CodingKeys, _ def: Int) -> Int {
            if let v = try? c.decode(Int.self, forKey: key) { return v }
            if let v = try? c.decode(Double.self, forKey: key) { return Int(v.rounded()) }
            return def
        }

        controlEnabled = bool(.controlEnabled, fallback.controlEnabled)
        continuousSend = bool(.continuousSend, fallback.continuousSend)
        classFilterEnabled = bool(.classFilterEnabled, fallback.classFilterEnabled)
        lockEnabled = bool(.lockEnabled, fallback.lockEnabled)
        predictionEnabled = bool(.predictionEnabled, fallback.predictionEnabled)

        targetMode = (try? c.decode(TargetMode.self, forKey: .targetMode)) ?? fallback.targetMode
        aimPart = (try? c.decode(AimPart.self, forKey: .aimPart)) ?? fallback.aimPart

        crosshairX = number(.crosshairX, fallback.crosshairX)
        crosshairY = number(.crosshairY, fallback.crosshairY)
        kp = number(.kp, fallback.kp)
        deadzonePx = number(.deadzonePx, fallback.deadzonePx)
        maxStepPx = number(.maxStepPx, fallback.maxStepPx)
        smoothing = number(.smoothing, fallback.smoothing)
        accelExponent = number(.accelExponent, fallback.accelExponent)
        minConfidence = number(.minConfidence, fallback.minConfidence)
        predictionGain = number(.predictionGain, fallback.predictionGain)
        timeoutMs = int(.timeoutMs, fallback.timeoutMs)
        lockHoldMs = int(.lockHoldMs, fallback.lockHoldMs)
        maxSwitchDistancePx = number(.maxSwitchDistancePx, fallback.maxSwitchDistancePx)
    }
}

extension Double {
    func clamped(_ range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
