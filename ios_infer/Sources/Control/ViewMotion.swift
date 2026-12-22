import CoreVideo
import Foundation

/// 一帧的视角位移观测量（model px）。
struct ViewShift {
    /// 视角位移：画面内容向右移 = 视角向左转，所以与画面位移反号。
    var dx: Double
    var dy: Double
    /// 0~1，匹配残差越小越高。
    var confidence: Double
}

/// 画面全局运动观测：相邻两帧亮度图做 SAD 块匹配，量出这一帧视角转了多少。
///
/// 只做观测：结果只写进帧日志，不参与控制、不进 CTRL 回包。
/// 用途是给控制里按「发出量」累加的 M 一个独立实测对照，
/// 用来核对 gHat 标定准不准、延迟 D 设得对不对。
final class ViewMotion {
    /// 降采样后的亮度网格边长。
    static let gridSize = 96
    /// 搜索半径（网格 px）：±16 格 ≈ ±53 model px @320。
    private static let searchRadius = 16
    /// SAD 采样步长（网格 px）。
    private static let sampleStep = 3
    /// 遮蔽检测框时外扩的格数，避开框边缘抖动。
    private static let maskPadding = 2
    /// 平均残差到 0 置信度的缩放：err = 24 即置信度 0。
    private static let errorScale = 24.0
    /// 低于该置信度视为本帧测不准。
    private static let minConfidence = 0.35
    /// 参于匹配的最少采样点数，太少说明画面被框遮没了。
    private static let minSamples = 64

    private var prev: [UInt8]?
    private var lastInputSize = 0

    /// 累计实测视角位移（model px）。
    private(set) var accumX: Double = 0
    private(set) var accumY: Double = 0

    func reset() {
        prev = nil
        lastInputSize = 0
        accumX = 0
        accumY = 0
    }

    /// 输入解码后的 ROI 画面 + 本帧检测框（用于遮蔽会自己动的目标）+ 当前输入边长。
    /// 第一帧、画面尺寸变化后、或置信度不足时返回 nil。
    func update(pixelBuffer: CVPixelBuffer, ignoring boxes: [Detection], inputSize: Int) -> ViewShift? {
        guard let grid = Self.lumaGrid(from: pixelBuffer) else { return nil }
        return update(grid: grid, ignoring: boxes, inputSize: inputSize)
    }

    /// 纯计算部分：喂 96×96 亮度网格，和 `update(pixelBuffer:)` 等价。
    func update(grid: [UInt8], ignoring boxes: [Detection], inputSize: Int) -> ViewShift? {
        guard inputSize > 0, grid.count == Self.gridSize * Self.gridSize else { return nil }

        // 320 ↔ 416 切换后两张图的尺度不同，没法直接比，从头再攒。
        if lastInputSize != inputSize {
            reset()
            lastInputSize = inputSize
        }
        guard let previous = prev else {
            prev = grid
            return nil
        }
        prev = grid

        let size = Self.gridSize
        let radius = Self.searchRadius
        let span = 2 * radius + 1
        let masked = Self.mask(boxes: boxes, inputSize: inputSize)

        // 采样点只取能覆盖整个搜索范围的内部区域，避免每个偏移算不同的边界。
        let low = radius
        let high = size - 1 - radius
        guard high > low else { return nil }

        var sad = [Double](repeating: 0, count: span * span)
        var counts = [Int](repeating: 0, count: span * span)

        for y in stride(from: low, through: high, by: Self.sampleStep) {
            for x in stride(from: low, through: high, by: Self.sampleStep) {
                guard !masked[y * size + x] else { continue }
                let current = Int(grid[y * size + x])
                for oy in -radius...radius {
                    let py = y - oy
                    for ox in -radius...radius {
                        let px = x - ox
                        guard !masked[py * size + px] else { continue }
                        let index = (oy + radius) * span + (ox + radius)
                        sad[index] += Double(abs(current - Int(previous[py * size + px])))
                        counts[index] += 1
                    }
                }
            }
        }

        // 取残差最小的偏移；样本太少的一律不参与比较。
        var bestIndex = -1
        var bestSAD = Double.greatestFiniteMagnitude
        for i in 0..<(span * span) where counts[i] >= Self.minSamples {
            if sad[i] < bestSAD {
                bestSAD = sad[i]
                bestIndex = i
            }
        }
        guard bestIndex >= 0 else { return nil }

        let bestX = bestIndex % span - radius
        let bestY = bestIndex / span - radius
        let err = bestSAD / Double(counts[bestIndex])
        let confidence = max(0, 1 - err / Self.errorScale)
        guard confidence >= Self.minConfidence else { return nil }

        // 抛物线亚像素：用最佳偏移的四个邻居拟合顶点，把整数格补成小数格。
        func sadAt(_ x: Int, _ y: Int) -> Double? {
            guard x >= -radius, x <= radius, y >= -radius, y <= radius else { return nil }
            let index = (y + radius) * span + (x + radius)
            return counts[index] >= Self.minSamples ? sad[index] : nil
        }
        let center = sad[bestIndex]
        let subX = Self.subpixel(
            minus: sadAt(bestX - 1, bestY), center: center, plus: sadAt(bestX + 1, bestY)
        )
        let subY = Self.subpixel(
            minus: sadAt(bestX, bestY - 1), center: center, plus: sadAt(bestX, bestY + 1)
        )

        // 画面内容移了 ox 格 = 视角往反方向转了 ox 格。
        let scale = Double(inputSize) / Double(size)
        let viewX = -(Double(bestX) + subX) * scale
        let viewY = -(Double(bestY) + subY) * scale

        accumX += viewX
        accumY += viewY
        return ViewShift(dx: viewX, dy: viewY, confidence: confidence)
    }

    // MARK: - 内部

    /// 抛物线顶点偏移（SAD 越小越好），限制在 ±0.5 格内防止拟合跑飞。
    private static func subpixel(minus: Double?, center: Double, plus: Double?) -> Double {
        guard let minus, let plus else { return 0 }
        let denominator = minus - 2 * center + plus
        guard denominator > 1e-6 else { return 0 }
        let delta = 0.5 * (minus - plus) / denominator
        return min(max(delta, -0.5), 0.5)
    }

    /// 把检测框（model px）铺到网格上并外扩几格，这些点不参与匹配。
    private static func mask(boxes: [Detection], inputSize: Int) -> [Bool] {
        let size = gridSize
        var masked = [Bool](repeating: false, count: size * size)
        guard !boxes.isEmpty else { return masked }
        let scale = Double(size) / Double(inputSize)
        for box in boxes {
            let x1 = Int((Double(box.x1) * scale).rounded(.down)) - maskPadding
            let y1 = Int((Double(box.y1) * scale).rounded(.down)) - maskPadding
            let x2 = Int((Double(box.x2) * scale).rounded(.up)) + maskPadding
            let y2 = Int((Double(box.y2) * scale).rounded(.up)) + maskPadding
            let left = max(0, x1)
            let right = min(size - 1, x2)
            let top = max(0, y1)
            let bottom = min(size - 1, y2)
            guard left <= right, top <= bottom else { continue }
            for y in top...bottom {
                let row = y * size
                for x in left...right {
                    masked[row + x] = true
                }
            }
        }
        return masked
    }

    /// BGRA 画面 → 96×96 亮度（取 G 通道），最近邻采样。
    private static func lumaGrid(from buffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, height > 0, bytesPerRow > 0,
              let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }

        let size = gridSize
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var grid = [UInt8](repeating: 0, count: size * size)
        for gy in 0..<size {
            let sy = min(height - 1, gy * height / size)
            let row = sy * bytesPerRow
            for gx in 0..<size {
                let sx = min(width - 1, gx * width / size)
                grid[gy * size + gx] = ptr[row + sx * 4 + 1]
            }
        }
        return grid
    }
}
