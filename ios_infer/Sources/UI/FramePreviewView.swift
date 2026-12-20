import SwiftUI

/// 320x320 ROI 回显：检测框 + 中心准星。所有坐标按 320 输入空间线性缩放到显示尺寸。
struct FramePreviewView: View {
    let image: UIImage?
    let detections: [Detection]
    let showBoxes: Bool
    let showCrosshair: Bool

    private let inputSize = CGFloat(Proto.inputSize)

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
                Text("等待 Android 320×320 画面…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Canvas { context, size in
                let side = min(size.width, size.height)
                guard side > 0 else { return }
                let scale = side / inputSize
                let ox = (size.width - side) / 2
                let oy = (size.height - side) / 2

                if showCrosshair {
                    let cx = ox + side / 2
                    let cy = oy + side / 2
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
                }

                if showBoxes {
                    for det in detections {
                        let color = ClassCatalog.color(det.classId)
                        let x1 = ox + CGFloat(det.x1) * scale
                        let y1 = oy + CGFloat(det.y1) * scale
                        let x2 = ox + CGFloat(det.x2) * scale
                        let y2 = oy + CGFloat(det.y2) * scale
                        guard x2 > x1, y2 > y1 else { continue }

                        let rect = CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
                        context.stroke(
                            Path(rect),
                            with: .color(color),
                            lineWidth: 2
                        )

                        let label = "\(ClassCatalog.name(det.classId)) \(String(format: "%.2f", det.score))"
                        let text = Text(label)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundColor(color)
                        context.draw(
                            text,
                            at: CGPoint(x: x1, y: max(y1 - 7, 6)),
                            anchor: .leading
                        )
                    }
                }
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
