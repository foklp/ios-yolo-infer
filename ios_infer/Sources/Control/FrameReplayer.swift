import Foundation

/// 日志里的一帧：输入（检测框）、当时的参数快照、当时真实发出的输出。
struct LoggedFrame {
    /// 相对 session 起点的毫秒。
    var t: Double = 0
    var seq: UInt32 = 0
    var inferMs: UInt32 = 0
    var detections: [Detection] = []
    /// 当时真实下发的 CTRL 字段。
    var outFlags: UInt8 = 0
    var outTargetIndex: Int32 = -1
    var outDX: Double = 0
    var outDY: Double = 0
    /// 当时是否处于手动测试窗口。
    var manual = false
    /// 当时的在线增益 gHat（session 起点时它是历史标定的结果，属于输入而非输出）。
    var gHat: Double = 1
    /// 参数发生变化的那几帧才带 cfg。
    var settings: ControlSettings?
}

/// 回放后的一帧对比。
struct ReplayRow {
    let seq: UInt32
    let t: Double
    let recordedDX: Double
    let recordedDY: Double
    let replayDX: Double
    let replayDY: Double
    let recordedTarget: Int32
    let replayTarget: Int32
    /// 两次位移的向量差（px）。
    var delta: Double {
        let dx = replayDX - recordedDX
        let dy = replayDY - recordedDY
        return (dx * dx + dy * dy).squareRoot()
    }
    var targetChanged: Bool { recordedTarget != replayTarget }
}

struct ReplayReport {
    var rows: [ReplayRow] = []
    var mismatches = 0
    var maxDelta = 0.0
    var worstSeq: UInt32?

    var text: String {
        guard !rows.isEmpty else { return "日志里没有可回放的帧" }
        var s = "回放 \(rows.count) 帧：\(mismatches) 帧与实战不一致，最大偏差 \(String(format: "%.3f", maxDelta)) px"
        if let worstSeq { s += "（seq \(worstSeq)）" }
        if mismatches == 0 { s += "\n逐帧完全一致，控制逻辑可复现。" }
        return s
    }
}

/// 离线回放：把 jsonl 里的检测框按原时间轴喂给一个全新的 ControlEngine，
/// 对比重算出的位移与当时真实发出的位移。
///
/// 用途：
/// - 验证某次改动到底有没有改变行为（同一份日志，改前改后各放一遍）。
/// - 复现「那一帧为什么突然拉过去」：日志里有完整的 e / μ0 / M / kp_eff / u。
///
/// 回放实例不写 UserDefaults、不碰正在运行的 `ControlEngine.shared`，
/// 因此可以在监听的同时回放，不影响实战。
enum FrameReplayer {

    enum ReplayError: LocalizedError {
        case unreadable
        case empty

        var errorDescription: String? {
            switch self {
            case .unreadable: return "日志文件读不出来"
            case .empty: return "日志里没有帧数据"
            }
        }
    }

    /// 解析一个 jsonl。多卷文件（`-part2`…）可以按顺序逐卷回放。
    static func load(_ url: URL) throws -> (startMs: Double, frames: [LoggedFrame]) {
        guard let data = FileManager.default.contents(atPath: url.path) else { throw ReplayError.unreadable }
        var startMs = 0.0
        var frames: [LoggedFrame] = []
        var pending: ControlSettings?

        for rawLine in data.split(separator: 0x0A) {
            guard !rawLine.isEmpty else { continue }
            guard let obj = try? JSONSerialization.jsonObject(with: rawLine) as? [String: Any] else { continue }

            if let event = obj["ev"] as? String, event == "start" {
                startMs = (obj["t0"] as? NSNumber)?.doubleValue ?? startMs
                continue
            }
            guard obj["det"] != nil else { continue }

            var frame = LoggedFrame()
            frame.t = (obj["t"] as? NSNumber)?.doubleValue ?? 0
            frame.seq = UInt32((obj["seq"] as? NSNumber)?.uint32Value ?? 0)
            frame.inferMs = UInt32((obj["infer"] as? NSNumber)?.uint32Value ?? 0)
            if let dets = obj["det"] as? [[NSNumber]] {
                frame.detections = dets.compactMap { a in
                    guard a.count >= 6 else { return nil }
                    return Detection(
                        x1: a[0].floatValue, y1: a[1].floatValue,
                        x2: a[2].floatValue, y2: a[3].floatValue,
                        score: a[4].floatValue, classId: a[5].intValue
                    )
                }
            }
            if let out = obj["out"] as? [String: NSNumber] {
                frame.outFlags = out["flags"]?.uint8Value ?? 0
                frame.outTargetIndex = out["ti"]?.int32Value ?? -1
                frame.outDX = out["dx"]?.doubleValue ?? 0
                frame.outDY = out["dy"]?.doubleValue ?? 0
            }
            if let dbg = obj["dbg"] as? [String: NSNumber] {
                frame.manual = (dbg["manual"]?.intValue ?? 0) != 0
                frame.gHat = dbg["g"]?.doubleValue ?? 1
            }
            if let cfg = obj["cfg"],
               let cfgData = try? JSONSerialization.data(withJSONObject: cfg),
               let decoded = try? JSONDecoder().decode(ControlSettings.self, from: cfgData) {
                pending = decoded.sanitized()
            }
            frame.settings = pending
            frames.append(frame)
        }
        return (startMs, frames)
    }

    /// 逐帧重放并对比。`engine` 默认新建一个不落地参数的实例，便于测试注入。
    static func replay(_ url: URL, engine: ControlEngine = ControlEngine(persistsSettings: false)) throws -> ReplayReport {
        let (startMs, frames) = try load(url)
        guard !frames.isEmpty else { throw ReplayError.empty }

        var report = ReplayReport()
        report.rows.reserveCapacity(frames.count)

        for (index, frame) in frames.enumerated() {
            if let settings = frame.settings {
                engine.update(settings)
            }
            // gHat 是跨 session 累积的：session 开始时的初值属于输入，不还原就会整体对不上。
            if index == 0 { engine.seedCalibrationForReplay(frame.gHat) }
            let nowMs = startMs + frame.t
            // 手动窗口直接按日志里的 manual 位对齐，保证发送窗口逐帧一致。
            engine.applyManualWindowForReplay(active: frame.manual, at: nowMs)

            let result = engine.evaluate(detections: frame.detections, nowMs: nowMs)
            let row = ReplayRow(
                seq: frame.seq,
                t: frame.t,
                recordedDX: frame.outDX,
                recordedDY: frame.outDY,
                replayDX: Double(result.dx),
                replayDY: Double(result.dy),
                recordedTarget: frame.outTargetIndex,
                replayTarget: result.targetIndex
            )
            if row.delta > report.maxDelta {
                report.maxDelta = row.delta
                report.worstSeq = frame.seq
            }
            // 位移差超过 0.01px 或换了目标就算不一致（浮点编码回读本身有 1e-6 量级误差）。
            if row.delta > 0.01 || row.targetChanged { report.mismatches += 1 }
            report.rows.append(row)
        }
        return report
    }
}
