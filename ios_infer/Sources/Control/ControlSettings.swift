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
    /// 配置版本：3 = ego-free IMM + 2-DOF PTOS + 速度前馈（needaimbot 风格）。
    /// 老配置（无该字段或 < 3）升级时新参数直接取默认值，旧的 kp / kd / leadMs 只留作兼容不再参与运算。
    var configVersion = 3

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
    /// 旧版控制强度：仅作兼容保留，不再参与运算（新算法见下面 kpLo / kpHi）。
    var kp: Double = 1.0
    /// 死区（像素）：误差绝对值小于该值不产生位移（等价于 db 的硬截断补充）。
    var deadzonePx: Double = 3
    /// 单帧最大位移限幅（像素，按向量幅值一起缩）。
    var maxStepPx: Double = 48
    /// 旧版微分项：仅作兼容保留。延迟下 D 项是加振不是减振，不再使用。
    var kd: Double = 0
    /// 最低置信度：低于该值的框不参与选目标（不影响回包里的框）。
    var minConfidence: Double = 0.35
    /// 控制超时阈值（毫秒）：由安卓执行端判断，iOS 不用它清零本帧位移。
    var timeoutMs: Int = 150
    /// 旧版延迟补偿（毫秒）：仅作兼容保留，改用下面以帧为单位的 lead。
    var leadMs: Int = 30

    // MARK: - needaimbot 风格控制律

    /// 相机延迟帧数 D（含整条链路），默认 0 帧（画面不滞后），允许小数（1.5 = 一帧半）。
    var deadtimeFrames: Double = 0.0
    /// 前馈提前量（帧）：在 D 之外再多预测 lead 帧。
    var lead: Double = 1.0
    /// 低段增益：小误差时用，稳。
    var kpLo: Double = 0.34
    /// 高段增益：大误差时用，快。
    var kpHi: Double = 0.85
    /// 2-DOF 低段拐点（像素）：误差等于 db 时增益取两段中值。
    var dbPx: Double = 2.6
    /// 2-DOF 高段拐点（像素）：误差超过它基本走满 kpHi。
    var rAcqPx: Double = 18
    /// 速度前馈系数。
    var kFF: Double = 1.02
    /// 静止模式抑制：μ0 越大前馈越弱，1 = 完全抑制。
    var wStat: Double = 1.0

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
        /// 延迟补偿范围（毫秒），0 = 关闭预测（旧字段，仅兼容）。
        static let lead = 0...100
        static let lockHold = 50...2000
        static let switchDistance = 10.0...320.0
        /// 准星坐标：按最大支持边长（416）留足，UI 再按当前边长收窄。
        static let crosshair = 0.0...416.0
        static let timeoutOptions = [100, 150, 200]

        /// 相机延迟帧数 D：0~4 帧。
        static let deadtime = 0.0...4.0
        /// 前馈提前量：0~4 帧。
        static let leadFrames = 0.0...4.0
        static let kpLo = 0.05...1.0
        static let kpHi = 0.05...1.5
        static let db = 0.2...40.0
        static let rAcq = 2.0...120.0
        static let kFF = 0.0...3.0
        static let wStat = 0.0...1.0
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
        s.deadtimeFrames = s.deadtimeFrames.clamped(Limits.deadtime)
        s.lead = s.lead.clamped(Limits.leadFrames)
        s.kpLo = s.kpLo.clamped(Limits.kpLo)
        s.kpHi = s.kpHi.clamped(Limits.kpHi)
        s.dbPx = s.dbPx.clamped(Limits.db)
        s.rAcqPx = s.rAcqPx.clamped(Limits.rAcq)
        s.kFF = s.kFF.clamped(Limits.kFF)
        s.wStat = s.wStat.clamped(Limits.wStat)
        if !Limits.timeoutOptions.contains(s.timeoutMs) {
            s.timeoutMs = 150
        }
        return s
    }

    /// 设置项摘要，用于调试区显示。
    var summary: String {
        "\(targetMode.title) · \(aimPart.title) · kp \(String(format: "%.2f/%.2f", kpLo, kpHi)) · D \(String(format: "%.1f", deadtimeFrames)) 帧"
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
        case deadtimeFrames, lead, kpLo, kpHi, dbPx, rAcqPx, kFF, wStat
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

        deadtimeFrames = number(.deadtimeFrames, fallback.deadtimeFrames)
        lead = number(.lead, fallback.lead)
        kpLo = number(.kpLo, fallback.kpLo)
        kpHi = number(.kpHi, fallback.kpHi)
        dbPx = number(.dbPx, fallback.dbPx)
        rAcqPx = number(.rAcqPx, fallback.rAcqPx)
        kFF = number(.kFF, fallback.kFF)
        wStat = number(.wStat, fallback.wStat)

        // 老配置的 kp 语义已变（误差乘系数），统一归到新默认值；新参数本身就走默认值。
        if configVersion < 2 {
            kp = fallback.kp
        }
        configVersion = 3
    }
}

extension Double {
    func clamped(_ range: ClosedRange<Double>) -> Double {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
