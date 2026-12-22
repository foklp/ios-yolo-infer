import Foundation

/// 单个跟踪目标：常速度 Kalman，状态 `[px, py, vx, vy]`（像素、像素/秒）。
struct Track {
    /// 跟踪器内部自增 id，选目标/锁定都按它，不受检测框排序影响。
    let id: Int
    /// 滤波后的中心位置。
    var x: Double
    var y: Double
    /// 滤波后的速度。
    var vx: Double
    var vy: Double
    /// 4x4 协方差，行优先展开。
    var covariance: [Double]
    /// 连续未匹配帧数。
    var missed: Int
    /// 累计匹配次数。
    var hits: Int
    /// 本帧关联到的检测下标（回包 detections 的下标），-1 = 本帧未匹配。
    var detectionIndex: Int
    /// 本帧关联到的原始检测框，用于类别/置信度过滤与 IoU 关联。
    var detection: Detection?

    /// 本帧是否有检测框匹配上。
    var matched: Bool { detectionIndex >= 0 }
}

/// Kalman 常速度跟踪器。
///
/// 每帧由 `ControlEngine.evaluate` 调用一次 `update`。只服务于自瞄内部：
/// 输出稳定的 trackId、平滑后的位置与速度，不参与 CTRL 协议，
/// 也不改变回包里检测框的顺序和数值。
final class TargetTracker {
    /// 关联门限：预测位置中心距 < 60px，或与上一帧框 IoU > 0.3。
    private static let gateDistance: Double = 60
    private static let gateIoU: Float = 0.3
    /// 连续丢失超过 5 帧删除该 track。
    private static let maxMissed = 5
    /// 位置测量噪声（R = diag(9, 9)，σ = 3px）。
    private static let measurementVariance: Double = 9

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

    /// 每帧调用：预测 → 关联 → 更新 / 新建 / 淘汰。
    func update(_ detections: [Detection], nowMs: Double) {
        let dt = lastTimeMs.map { min(max((nowMs - $0) / 1000, 0), 0.25) } ?? 0
        lastTimeMs = nowMs

        // 1) 预测：位置前推，协方差 P = F·P·Fᵀ + Q
        for i in tracks.indices {
            tracks[i].detectionIndex = -1
            Self.predict(&tracks[i], dt: dt)
        }

        // 2) 关联：用预测位置做 gating，贪心从近到远配对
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
            Self.measurementUpdate(&tracks[pair.track], with: detections[pair.detection], index: pair.detection)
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

    // MARK: - Kalman

    /// 预测步：位置 += 速度·dt，协方差 += 过程噪声 Q = diag(2, 2, 20, 20)。
    private static func predict(_ track: inout Track, dt: Double) {
        guard dt > 0 else { return }

        track.x += track.vx * dt
        track.y += track.vy * dt
        track.covariance = propagate(track.covariance, dt: dt)
    }

    /// P ← F·P·Fᵀ + Q，F 为常速度状态转移矩阵。
    private static func propagate(_ p: [Double], dt: Double) -> [Double] {
        var fp = p
        // F·P：前两行叠加 dt 倍的速度行
        for j in 0..<4 {
            fp[j] = p[j] + dt * p[8 + j]
            fp[4 + j] = p[4 + j] + dt * p[12 + j]
            fp[8 + j] = p[8 + j]
            fp[12 + j] = p[12 + j]
        }
        var out = fp
        // (F·P)·Fᵀ：前两列叠加 dt 倍的速度列
        for i in 0..<4 {
            out[i * 4] = fp[i * 4] + dt * fp[i * 4 + 2]
            out[i * 4 + 1] = fp[i * 4 + 1] + dt * fp[i * 4 + 3]
            out[i * 4 + 2] = fp[i * 4 + 2]
            out[i * 4 + 3] = fp[i * 4 + 3]
        }
        out[0] += 2
        out[5] += 2
        out[10] += 20
        out[15] += 20
        return out
    }

    /// 更新步：K = P·Hᵀ·(H·P·Hᵀ + R)⁻¹，x += K·(z − H·x)，P = (I − K·H)·P。
    private static func measurementUpdate(_ track: inout Track, with detection: Detection, index: Int) {
        let zx = (Double(detection.x1) + Double(detection.x2)) / 2
        let zy = (Double(detection.y1) + Double(detection.y2)) / 2
        let p = track.covariance
        let r = measurementVariance

        // S = H·P·Hᵀ + R（2x2，H 取前两行）
        let s00 = p[0] + r
        let s01 = p[1]
        let s10 = p[4]
        let s11 = p[5] + r
        let det = s00 * s11 - s01 * s10
        guard det != 0 else { return }

        let i00 = s11 / det
        let i01 = -s01 / det
        let i10 = -s10 / det
        let i11 = s00 / det

        // K = P·Hᵀ·S⁻¹（4x2）
        var k = [Double](repeating: 0, count: 8)
        for i in 0..<4 {
            let a = p[i * 4]
            let b = p[i * 4 + 1]
            k[i * 2] = a * i00 + b * i10
            k[i * 2 + 1] = a * i01 + b * i11
        }

        // 新息 z − H·x
        let yx = zx - track.x
        let yy = zy - track.y
        track.x += k[0] * yx + k[1] * yy
        track.y += k[2] * yx + k[3] * yy
        track.vx += k[4] * yx + k[5] * yy
        track.vy += k[6] * yx + k[7] * yy

        var next = p
        for i in 0..<4 {
            for j in 0..<4 {
                next[i * 4 + j] = p[i * 4 + j] - (k[i * 2] * p[j] + k[i * 2 + 1] * p[4 + j])
            }
        }
        track.covariance = next

        track.detectionIndex = index
        track.detection = detection
        track.missed = 0
        track.hits += 1
    }

    private static func makeTrack(id: Int, detection: Detection, index: Int) -> Track {
        let cx = (Double(detection.x1) + Double(detection.x2)) / 2
        let cy = (Double(detection.y1) + Double(detection.y2)) / 2
        // 初值 P = diag(100, 100, 90000, 90000)：位置 σ=10px，速度 σ=300px/s。
        // 速度方差给足，新目标跑起来 3~5 帧就能跟上；给小了会因为过早相信“速度为 0”
        // 而长时间低估速度，延迟预测就失效。
        var p = [Double](repeating: 0, count: 16)
        p[0] = 100
        p[5] = 100
        p[10] = 90000
        p[15] = 90000
        return Track(
            id: id,
            x: cx,
            y: cy,
            vx: 0,
            vy: 0,
            covariance: p,
            missed: 0,
            hits: 1,
            detectionIndex: index,
            detection: detection
        )
    }
}
