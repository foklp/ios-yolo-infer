import SwiftUI

/// 320/416 ROI 回显：检测框 + 中心准星 + 当前锁定目标。
/// 所有坐标按输入空间（320 或 416）线性缩放到显示尺寸。
struct FramePreviewView: View {
    let image: UIImage?
    let detections: [Detection]
    let showBoxes: Bool
    let showCrosshair: Bool
    /// 准星位置（输入空间），默认正中心，可在参数区改。
    var crosshair: CGPoint = CGPoint(x: 160, y: 160)
    /// 控制选中的目标下标，用于高亮。
    var targetIndex: Int? = nil
    /// 模型输入边长（320 / 416）。
    var inputSide: Int = InputSizeStore.shared.value

    private var inputSize: CGFloat { CGFloat(inputSide) }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.black.opacity(0.55))

            if let image {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
            } else {
                Text("等待 Android \(inputSide)×\(inputSide) 画面…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Canvas { context, size in
                let side = min(size.width, size.height)
                guard side > 0 else { return }
                let scale = side / inputSize
                let ox = (size.width - side) / 2
                let oy = (size.height - side) / 2

                if showBoxes {
                    for (index, det) in detections.enumerated() {
                        let isTarget = targetIndex == index
                        let color = ClassCatalog.color(det.classId)
                        let x1 = ox + CGFloat(det.x1) * scale
                        let y1 = oy + CGFloat(det.y1) * scale
                        let x2 = ox + CGFloat(det.x2) * scale
                        let y2 = oy + CGFloat(det.y2) * scale
                        guard x2 > x1, y2 > y1 else { continue }

                        let rect = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
                        if isTarget {
                            context.stroke(
                                Path(rect),
                                with: .color(CSPalette.accent),
                                lineWidth: 2.5
                            )
                        }
                        context.stroke(
                            Path(rect),
                            with: .color(color),
                            lineWidth: isTarget ? 1 : 2
                        )

                        let label = isTarget
                            ? "目标 \(ClassCatalog.name(det.classId)) \(String(format: "%.2f", det.score))"
                            : "\(ClassCatalog.name(det.classId)) \(String(format: "%.2f", det.score))"
                        let text = Text(label)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(isTarget ? CSPalette.accent : color)
                        context.draw(
                            text,
                            at: CGPoint(x: x1, y: max(y1 - 7, 6)),
                            anchor: .leading
                        )
                    }
                }

                if showCrosshair {
                    let cx = ox + crosshair.x * scale
                    let cy = oy + crosshair.y * scale
                    let arm = 9 * scale
                    var cross = Path()
                    cross.move(to: CGPoint(x: cx - arm, y: cy))
                    cross.addLine(to: CGPoint(x: cx + arm, y: cy))
                    cross.move(to: CGPoint(x: cx, y: cy - arm))
                    cross.addLine(to: CGPoint(x: cx, y: cy + arm))
                    context.stroke(
                        cross,
                        with: .color(Color(red: 0, green: 1, blue: 0.53)),
                        lineWidth: 1.5
                    )
                    var dot = Path()
                    dot.addEllipse(in: CGRect(x: cx - 1.5, y: cy - 1.5, width: 3, height: 3))
                    context.fill(dot, with: .color(Color(red: 0, green: 1, blue: 0.53)))
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
