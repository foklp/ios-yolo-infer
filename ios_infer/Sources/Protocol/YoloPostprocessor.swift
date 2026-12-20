import Foundation

/// YOLOv5 风格 320x320 输出解码，与 Android 端保持同一套参数。
///
/// anchors 数量：40*40 + 20*20 + 10*10 = 2100（stride 8/16/32）
/// 每行通道数：
///   - 14 = cx,cy,w,h + obj + 9 类          （带 objectness）
///   - 13 = cx,cy,w,h + 9 类                （无 objectness，class score 即置信度）
/// 输出张量布局支持三种：1x2100xC、2100xC、Cx2100。
struct YoloPostprocessor {
    let inputSize: Int
    let numClasses: Int
    let confThreshold: Float
    let iouThreshold: Float
    let maxDetections: Int

    static let anchorCount = 2100

    init(
        inputSize: Int = Proto.inputSize,
        numClasses: Int = 9,
        confThreshold: Float = 0.25,
        iouThreshold: Float = 0.45,
        maxDetections: Int = 100
    ) {
        self.inputSize = inputSize
        self.numClasses = numClasses
        self.confThreshold = confThreshold
        self.iouThreshold = iouThreshold
        self.maxDetections = maxDetections
    }

    /// - Parameters:
    ///   - values: 输出张量，行主序展平
    ///   - shape: 张量维度，如 [1, 2100, 14]
    func decode(values: [Float], shape: [Int]) -> [Detection] {
        Self.nms(candidates(values: values, shape: shape), iouThreshold: iouThreshold, maxDetections: maxDetections)
    }

    /// 部分导出会拆成多个输出头，这里逐张量取候选后统一做一次 NMS。
    func decode(tensors: [(values: [Float], shape: [Int])]) -> [Detection] {
        var all: [Detection] = []
        for t in tensors {
            all.append(contentsOf: candidates(values: t.values, shape: t.shape))
        }
        return Self.nms(all, iouThreshold: iouThreshold, maxDetections: maxDetections)
    }

    func candidates(values: [Float], shape: [Int]) -> [Detection] {
        guard let layout = Self.resolveLayout(shape: shape) else { return [] }
        guard values.count >= layout.anchorCount * layout.channels else { return [] }

        let stride = layout.channels
        let n = layout.anchorCount
        let hasObjectness = stride == 4 + 1 + numClasses
        guard stride == 4 + numClasses || hasObjectness else { return [] }

        var found: [Detection] = []
        found.reserveCapacity(64)

        for i in 0..<n {
            let base = layout.anchorMajor ? i * stride : i
            let step = layout.anchorMajor ? 1 : n

            func at(_ k: Int) -> Float { values[base + k * step] }

            let cx = at(0)
            let cy = at(1)
            let w = at(2)
            let h = at(3)

            var objectness: Float = 1
            var classOffset = 4
            if hasObjectness {
                objectness = at(4)
                classOffset = 5
            }
            guard objectness >= confThreshold else { continue }

            var bestScore: Float = 0
            var bestClass = -1
            for c in 0..<numClasses {
                let s = at(classOffset + c)
                if s > bestScore {
                    bestScore = s
                    bestClass = c
                }
            }
            guard bestClass >= 0 else { continue }
            let score = objectness * bestScore
            guard score >= confThreshold else { continue }

            let det = Detection(
                x1: cx - w / 2,
                y1: cy - h / 2,
                x2: cx + w / 2,
                y2: cy + h / 2,
                score: score,
                classId: bestClass
            )
            found.append(Self.clamped(det, size: Float(inputSize)))
        }

        return found
    }

    // MARK: - 布局推断

    struct Layout {
        let anchorCount: Int
        let channels: Int
        /// true: [anchor][channel]；false: [channel][anchor]
        let anchorMajor: Bool
    }

    /// 兼容 1x2100xC / 2100xC / Cx2100 以及把 batch 压掉的写法。
    static func resolveLayout(shape: [Int]) -> Layout? {
        let d = shape.filter { $0 > 0 }
        guard d.count >= 2 else { return nil }
        let a = d[d.count - 2]
        let b = d[d.count - 1]

        if a == anchorCount && (b == 13 || b == 14) {
            return Layout(anchorCount: a, channels: b, anchorMajor: true)
        }
        if b == anchorCount && (a == 13 || a == 14) {
            return Layout(anchorCount: b, channels: a, anchorMajor: false)
        }
        // 兜底：总元素数能被 2100 整除就按通道数推断
        let total = d.reduce(1, *)
        if total % anchorCount == 0 {
            let c = total / anchorCount
            if c == 13 || c == 14 {
                return Layout(anchorCount: anchorCount, channels: c, anchorMajor: true)
            }
        }
        return nil
    }

    /// 有些导出会把坐标归一化到 0..1，这里做一次自适应还原。
    static func clamped(_ d: Detection, size: Float) -> Detection {
        var det = d
        if det.x2 <= 2.0 && det.y2 <= 2.0 && det.width <= 2.0 && det.height <= 2.0 {
            det.x1 *= size
            det.y1 *= size
            det.x2 *= size
            det.y2 *= size
        }
        det.x1 = min(max(det.x1, 0), size)
        det.y1 = min(max(det.y1, 0), size)
        det.x2 = min(max(det.x2, 0), size)
        det.y2 = min(max(det.y2, 0), size)
        return det
    }

    // MARK: - NMS

    /// 按类别做贪心 NMS（同类互相抑制），与 Android 端一致。
    static func nms(_ input: [Detection], iouThreshold: Float, maxDetections: Int) -> [Detection] {
        guard !input.isEmpty else { return [] }
        let sorted = input.sorted { $0.score > $1.score }

        var suppressed = [Bool](repeating: false, count: sorted.count)
        var kept: [Detection] = []
        kept.reserveCapacity(min(sorted.count, maxDetections))

        for i in 0..<sorted.count {
            if suppressed[i] { continue }
            let a = sorted[i]
            kept.append(a)
            if kept.count >= maxDetections { break }
            for j in (i + 1)..<sorted.count where !suppressed[j] {
                guard sorted[j].classId == a.classId else { continue }
                if a.iou(sorted[j]) > iouThreshold {
                    suppressed[j] = true
                }
            }
        }
        return kept
    }
}
