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
}

/// 控制参数。全部持久化、运行中修改立即生效（下一帧就按新参数算）。
struct ControlSettings: Codable, Equatable {
    /// 配置版本：2 = deadbeat + Kalman 算法。老配置（无该字段）升级时把 kp 归到新默认值，
    /// 因为旧 kp 的语义（误差乘系数）和新算法（u = kp·e/gHat）已经不一样了。
    var configVersion = 2

    // MARK: 开关
    /// 控制总开关：默认关闭，关闭时只回原始检测框，dx/dy 恒为 0。
    var controlEnabled = false
    /// 连续发送：关闭时只在「手动测试」的短窗口内回带位移。
    var continuousSend = false
    /// 类目过滤总开关：关闭后回包/上屏/选目标都使用模型全部类目（便于排查漏检）。
    var classFilterEnabled = true
    /// 锁定保持开关：按 trackId 维持同一个目标，避免多目标时来回跳。
    var lockEnabled = true

    // MARK: 目标
    var targetMode: TargetMode = .nearestCrosshair
    var aimPart: AimPart = .both
    /// 准星在 320 ROI 内的位置，默认正中心。
    var crosshairX: Double = 160
    var crosshairY: Double = 160

    // MARK: 位移计算
    /// 控制强度：u = kp·e / gHat，1.0 + gHat 收敛后等于 1 帧到位。
    var kp: Double = 1.0
    /// 死区（像素）：误差绝对值小于该值不产生位移。
    var deadzonePx: Double = 3
    /// 单帧最大位移限幅（像素，逐轴）。
    var maxStepPx: Double = 48
    /// 微分项系数：u += kd·(e − e_prev)，0 = 关闭。
    var kd: Double = 0
    /// 最低置信度：低于该值的框不参与选目标（不影响回包里的框）。
    var minConfidence: Double = 0.35
    /// 控制超时阈值（毫秒）：由安卓执行端判断，iOS 不用它清零本帧位移。
    var timeoutMs: Int = 150
    /// 延迟补偿（毫秒）：按跟踪速度把目标点前推，0 = 不做预测。
    var leadMs: Int = 30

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
        static let kd = 0.0...0.3
        static let minConfidence = 0.0...0.95
        /// 延迟补偿范围（毫秒），0 = 关闭预测。
        static let lead = 0...100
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
        s.kd = s.kd.clamped(Limits.kd)
        s.minConfidence = s.minConfidence.clamped(Limits.minConfidence)
        s.leadMs = min(max(s.leadMs, Limits.lead.lowerBound), Limits.lead.upperBound)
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
        case configVersion
        case controlEnabled, continuousSend, classFilterEnabled, lockEnabled
        case targetMode, aimPart, crosshairX, crosshairY
        case kp, deadzonePx, maxStepPx, kd, minConfidence, timeoutMs, leadMs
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

        configVersion = int(.configVersion, 0)

        controlEnabled = bool(.controlEnabled, fallback.controlEnabled)
        continuousSend = bool(.continuousSend, fallback.continuousSend)
        classFilterEnabled = bool(.classFilterEnabled, fallback.classFilterEnabled)
        lockEnabled = bool(.lockEnabled, fallback.lockEnabled)

        targetMode = (try? c.decode(TargetMode.self, forKey: .targetMode)) ?? fallback.targetMode
        aimPart = (try? c.decode(AimPart.self, forKey: .aimPart)) ?? fallback.aimPart

        crosshairX = number(.crosshairX, fallback.crosshairX)
        crosshairY = number(.crosshairY, fallback.crosshairY)
        kp = number(.kp, fallback.kp)
        deadzonePx = number(.deadzonePx, fallback.deadzonePx)
        maxStepPx = number(.maxStepPx, fallback.maxStepPx)
        kd = number(.kd, fallback.kd)
        minConfidence = number(.minConfidence, fallback.minConfidence)
        timeoutMs = int(.timeoutMs, fallback.timeoutMs)
        leadMs = int(.leadMs, fallback.leadMs)
        lockHoldMs = int(.lockHoldMs, fallback.lockHoldMs)
        maxSwitchDistancePx = number(.maxSwitchDistancePx, fallback.maxSwitchDistancePx)

        // 老配置的 kp 语义已变（0.6 会让 deadbeat 变成 3~4 帧的慢跟），统一归到新默认值。
        if configVersion < 2 {
            kp = fallback.kp
        }
        configVersion = 2
    }
}

extension Double {
    func clamped(_ range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
