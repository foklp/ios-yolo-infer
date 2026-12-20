import Foundation

/// 类目过滤：只作用于推理完成后的输出，不改模型、不重载 Session。
/// 未勾选类目在回包与 iOS 画面里都不再出现。
final class ClassFilterStore {
    static let shared = ClassFilterStore()

    private let defaults: UserDefaults
    private let key = "coresight.enabled_classes"
    private let lock = NSLock()
    private var enabled: Set<Int>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let saved = defaults.array(forKey: key) as? [Int] {
            self.enabled = Set(saved.filter { $0 >= 0 && $0 < ClassCatalog.count })
        } else {
            // 没有记录时全部开启，保持原有行为。
            self.enabled = ClassCatalog.allIDs
        }
    }

    var enabledIDs: Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    func isEnabled(_ classId: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled.contains(classId)
    }

    func setEnabled(_ classId: Int, _ on: Bool) {
        lock.lock()
        if on { enabled.insert(classId) } else { enabled.remove(classId) }
        let snapshot = enabled
        lock.unlock()
        defaults.set(snapshot.sorted(), forKey: key)
    }

    /// 推理后的输出过滤；全开时直接返回原数组，避免额外分配。
    func filter(_ detections: [Detection]) -> [Detection] {
        let ids = enabledIDs
        guard ids.count < ClassCatalog.count else { return detections }
        return detections.filter { ids.contains($0.classId) }
    }
}
