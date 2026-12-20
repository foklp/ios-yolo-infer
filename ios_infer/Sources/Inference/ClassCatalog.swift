import SwiftUI
import UIKit

/// 核视 CoreSight 的类目表：0..7 为实际类目，8 为保留占位。
struct DetectionClass: Identifiable, Hashable {
    let id: Int
    let name: String
    let uiColor: UIColor

    var color: Color { Color(uiColor: uiColor) }
}

enum ClassCatalog {
    static let items: [DetectionClass] = [
        DetectionClass(id: 0, name: "身（大灯泡）", uiColor: UIColor(red: 1.00, green: 0.23, blue: 0.19, alpha: 1)),
        DetectionClass(id: 1, name: "头", uiColor: UIColor(red: 1.00, green: 0.58, blue: 0.00, alpha: 1)),
        DetectionClass(id: 2, name: "队友", uiColor: UIColor(red: 0.20, green: 0.78, blue: 0.35, alpha: 1)),
        DetectionClass(id: 3, name: "小兵", uiColor: UIColor(red: 0.35, green: 0.78, blue: 0.98, alpha: 1)),
        DetectionClass(id: 4, name: "道具", uiColor: UIColor(red: 0.69, green: 0.32, blue: 0.87, alpha: 1)),
        DetectionClass(id: 5, name: "倒地", uiColor: UIColor(red: 1.00, green: 0.80, blue: 0.00, alpha: 1)),
        DetectionClass(id: 6, name: "负样本", uiColor: UIColor(red: 0.56, green: 0.56, blue: 0.58, alpha: 1)),
        DetectionClass(id: 7, name: "老太", uiColor: UIColor(red: 1.00, green: 0.18, blue: 0.33, alpha: 1)),
        DetectionClass(id: 8, name: "占位", uiColor: UIColor(red: 0.04, green: 0.52, blue: 1.00, alpha: 1)),
    ]

    static var count: Int { items.count }
    static var allIDs: Set<Int> { Set(items.map { $0.id }) }

    static func name(_ id: Int) -> String {
        items.first { $0.id == id }?.name ?? "cls\(id)"
    }

    static func uiColor(_ id: Int) -> UIColor {
        items.first { $0.id == id }?.uiColor ?? .systemGray
    }

    static func color(_ id: Int) -> Color {
        Color(uiColor: uiColor(id))
    }
}
