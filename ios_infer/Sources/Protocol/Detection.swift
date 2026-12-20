import Foundation

/// 一个检测框，坐标位于 320x320 输入空间（原点左上，单位像素）。
struct Detection {
    var x1: Float
    var y1: Float
    var x2: Float
    var y2: Float
    var score: Float
    var classId: Int

    var width: Float { x2 - x1 }
    var height: Float { y2 - y1 }

    var area: Float { max(0, width) * max(0, height) }

    /// 交并比，供 NMS 使用。
    func iou(_ other: Detection) -> Float {
        let ix1 = max(x1, other.x1)
        let iy1 = max(y1, other.y1)
        let ix2 = min(x2, other.x2)
        let iy2 = min(y2, other.y2)
        let iw = ix2 - ix1
        let ih = iy2 - iy1
        if iw <= 0 || ih <= 0 { return 0 }
        let inter = iw * ih
        let union = area + other.area - inter
        return union <= 0 ? 0 : inter / union
    }
}
