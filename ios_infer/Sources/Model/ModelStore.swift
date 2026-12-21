import Foundation

/// 关于已导入模型的一条元信息。
struct ModelInfo: Equatable {
    let url: URL
    let fileName: String
    let byteCount: Int64
    let modified: Date?

    var sizeText: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }

    var modifiedText: String {
        guard let modified else { return "-" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: modified)
    }
}

enum ModelStoreError: LocalizedError {
    case unsupported(String)
    case notFound
    case emptyFile

    var errorDescription: String? {
        switch self {
        case .unsupported(let ext):
            return "不支持的模型格式 .\(ext)，只接受 .onnx / .mlmodelc / .mlpackage"
        case .notFound:
            return "没有可用的模型文件，请先导入"
        case .emptyFile:
            return "模型文件为空，重新选择一次"
        }
    }
}

/// 模型文件管理：模型不内置进 IPA，由用户从「文件」里挑一个复制到沙盒。
///
/// 固定目录：`Documents/models/current.<ext>`
/// - 启动推理时优先加载它；
/// - 替换时覆盖同一个文件名，先停监听再重载引擎；
/// - 删除后回到「未加载模型」，只回空结果，协议链路仍然可用。
final class ModelStore {
    static let shared = ModelStore()

    static let supportedExtensions = ["onnx", "mlmodelc", "mlpackage"]

    private let fm = FileManager.default
    private let defaults = UserDefaults.standard
    private let keyCurrent = "coresight.model.current_file"

    var documentsDirectory: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    var modelsDirectory: URL {
        documentsDirectory.appendingPathComponent("models", isDirectory: true)
    }

    /// 保证 `Documents/models` 存在：开了文件共享后，「文件」App 里能直接看到这个目录，
    /// 用户可以绕过文件选择器，把 .onnx 拖进来后再启动。
    func ensureDirectory() {
        try? fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
    }

    /// 当前生效的模型文件（不存在则返回 nil）。
    var currentURL: URL? {
        if let name = defaults.string(forKey: keyCurrent) {
            let candidate = modelsDirectory.appendingPathComponent(name)
            if fm.fileExists(atPath: candidate.path) { return candidate }
        }
        // 兜底：目录里任意一个受支持的模型（用户通过「文件」App 直接拖进来的情况）。
        return scanModelsDirectory().first
    }

    func current() -> ModelInfo? {
        guard let url = currentURL else { return nil }
        return info(for: url)
    }

    /// 导入/替换：复制到 `Documents/models/current.<ext>` 并记录文件名。
    @discardableResult
    func importModel(from source: URL) throws -> ModelInfo {
        let ext = source.pathExtension.lowercased()
        guard Self.supportedExtensions.contains(ext) else {
            throw ModelStoreError.unsupported(ext.isEmpty ? "未知" : ext)
        }

        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        try fm.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        // 覆盖式替换：先删掉旧的 current.*，避免同目录留下两个模型。
        if let old = currentURL, old.pathExtension.lowercased() != ext {
            try? fm.removeItem(at: old)
        }
        let dest = modelsDirectory.appendingPathComponent("current.\(ext)")
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.copyItem(at: source, to: dest)

        let info = self.info(for: dest)
        guard info.byteCount > 0 else {
            try? fm.removeItem(at: dest)
            throw ModelStoreError.emptyFile
        }
        defaults.set(dest.lastPathComponent, forKey: keyCurrent)
        return info
    }

    /// 删除当前模型。
    func deleteCurrent() throws {
        guard let url = currentURL else {
            defaults.removeObject(forKey: keyCurrent)
            return
        }
        try fm.removeItem(at: url)
        defaults.removeObject(forKey: keyCurrent)
    }

    func info(for url: URL) -> ModelInfo {
        let byteCount = Self.byteCount(of: url)
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return ModelInfo(
            url: url,
            fileName: url.lastPathComponent,
            byteCount: byteCount,
            modified: modified
        )
    }

    // MARK: - 内部

    private func scanModelsDirectory() -> [URL] {
        guard let items = try? fm.contentsOfDirectory(
            at: modelsDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return items
            .filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 目录（.mlmodelc/.mlpackage）递归累加体积。
    static func byteCount(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            return Int64(size)
        }
        guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let item as URL in en {
            let size = (try? item.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            total += Int64(size)
        }
        return total
    }

    static func sizeText(of url: URL) -> String {
        ByteCountFormatter.string(fromByteCount: byteCount(of: url), countStyle: .file)
    }
}
