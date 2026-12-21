import Foundation

/// 模型输入边长（320 / 416）。
///
/// 整条链路都跟着它走：JPEG 解码缩放、ORT/Core ML 张量、后处理坐标空间、
/// 准星与位移比例、回显缩放、以及 TCP 帧的 `w/h` 校验。
///
/// 换边长等于换模型输入，必须重建推理引擎，所以界面上改动会触发一次
/// 「停监听 → 重载模型」。默认 320，与原版模型一致。
final class InputSizeStore {
    static let shared = InputSizeStore()

    /// 支持切换的边长。
    static let options = [320, 416]

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key = "coresight.input_size"
    private var stored: Int

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.integer(forKey: key)
        self.stored = Self.options.contains(saved) ? saved : Proto.inputSize
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    /// 返回是否真的发生了变化。
    @discardableResult
    func set(_ size: Int) -> Bool {
        guard Self.options.contains(size) else { return false }
        lock.lock()
        let changed = stored != size
        stored = size
        lock.unlock()
        if changed {
            defaults.set(size, forKey: key)
        }
        return changed
    }
}
