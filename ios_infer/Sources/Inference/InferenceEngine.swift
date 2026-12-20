import CoreVideo
import Foundation

/// 推理引擎抽象：输入 320x320 BGRA pixelBuffer，输出 320 空间的检测框。
protocol InferenceEngine: AnyObject {
    var name: String { get }
    var inputSize: Int { get }
    func infer(pixelBuffer: CVPixelBuffer) throws -> [Detection]
}

enum InferenceError: LocalizedError {
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unavailable(let m): return m
        case .failed(let m): return m
        }
    }
}

enum InferMode: String, CaseIterable, Identifiable {
    case echo = "Echo"
    case infer = "推理"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .echo: return "Echo 测试"
        case .infer: return "推理"
        }
    }
}

enum TransportMode: String, CaseIterable, Identifiable {
    case tcp
    case udpEcho

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .tcp: return "TCP 9000"
        case .udpEcho: return "UDP 9000 (echo)"
        }
    }
}

/// 引擎工厂：优先 ONNX Runtime（编译了 ORT 版本时），否则 Core ML，最后空引擎。
enum InferenceSetup {
    struct Result {
        let engine: InferenceEngine?
        let name: String
        let detail: String
    }

    static func make(inputSize: Int = Proto.inputSize, numClasses: Int = 9) -> Result {
        var notes: [String] = []

        #if ORT_AVAILABLE
        if let url = bundledModel(extensions: ["onnx"]) {
            do {
                let engine = try ORTEngine(modelURL: url, inputSize: inputSize, numClasses: numClasses)
                return Result(engine: engine, name: engine.name, detail: "模型: \(url.lastPathComponent)")
            } catch {
                notes.append("ORT 加载失败: \(error.localizedDescription)")
            }
        } else {
            notes.append("包内/沙盒无 .onnx")
        }
        #endif

        if let url = bundledModel(extensions: ["mlmodelc"]) {
            if let engine = CoreMLEngine(modelURL: url, inputSize: inputSize, numClasses: numClasses) {
                return Result(engine: engine, name: engine.name, detail: "模型: \(url.lastPathComponent)")
            }
            notes.append("Core ML 加载失败: \(url.lastPathComponent)")
        } else {
            notes.append("包内/沙盒无 .mlmodelc")
        }

        notes.append("仅 Echo 可用，请按 docs/MODEL_AND_SIGNING.md 放入模型")
        return Result(engine: nil, name: "未加载模型", detail: notes.joined(separator: " · "))
    }

    /// 按优先级查模型：Bundle（App.app/ 根目录）→ 沙盒 Documents（可通过 ifuse/文件 App 放进去，重启生效）。
    static func bundledModel(extensions: [String]) -> URL? {
        if let url = modelInBundle(extensions: extensions) {
            return url
        }
        return modelInDocuments(extensions: extensions)
    }

    private static func modelInBundle(extensions: [String]) -> URL? {
        for ext in extensions {
            if let urls = Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: nil),
               let url = urls.first {
                return url
            }
            if let urls = Bundle.main.urls(forResourcesWithExtension: ext, subdirectory: "Models"),
               let url = urls.first {
                return url
            }
        }
        return nil
    }

    private static func modelInDocuments(extensions: [String]) -> URL? {
        guard let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return nil
        }
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: nil
        ) else {
            return nil
        }
        let sorted = items.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for ext in extensions {
            if let match = sorted.first(where: { $0.pathExtension == ext }) {
                return match
            }
        }
        return nil
    }
}

/// 协议请求 -> 推理 -> 响应。运行在服务端的推理队列（非主线程）。
final class InferCore {
    private let engine: InferenceEngine?
    private let lock = NSLock()
    private var mode: InferMode = .echo
    /// 引擎与 EP Session 在 InferCore 生命周期内常驻；这里只跳过首帧预热统计。
    private var completedInferences = 0

    init(engine: InferenceEngine?) {
        self.engine = engine
    }

    var hasEngine: Bool { engine != nil }
    var engineName: String { engine?.name ?? "未加载模型" }

    func setMode(_ newMode: InferMode) {
        lock.lock()
        mode = newMode
        lock.unlock()
    }

    private var currentMode: InferMode {
        lock.lock()
        defer { lock.unlock() }
        return mode
    }

    func respond(_ request: InferRequest) -> InferResponse {
        let empty = InferResponse(seq: request.seq, tsMs: request.tsMs, inferMs: 0, detections: [])

        if request.isEcho || currentMode == .echo {
            return empty
        }
        guard let engine else { return empty }
        guard let pixelBuffer = Self.pixelBuffer(for: request) else { return empty }

        let start = DispatchTime.now()
        let detections = (try? engine.infer(pixelBuffer: pixelBuffer)) ?? []
        let elapsed = TimeUtil.msSince(start)
        let isWarmup = completedInferences == 0
        completedInferences += 1

        return InferResponse(
            seq: request.seq,
            tsMs: request.tsMs,
            inferMs: isWarmup ? 0 : UInt32(max(0, elapsed.rounded())),
            detections: detections
        )
    }

    private static func pixelBuffer(for request: InferRequest) -> CVPixelBuffer? {
        let size = Proto.inputSize
        switch request.format {
        case .jpeg:
            return ImageDecoder.pixelBuffer(fromJPEG: request.payload, size: size)
        case .rgb888:
            return ImageDecoder.pixelBuffer(
                fromRGB: request.payload,
                width: Int(request.width),
                height: Int(request.height),
                size: size
            )
        case .rgb565:
            return ImageDecoder.pixelBuffer(
                fromRGB565: request.payload,
                width: Int(request.width),
                height: Int(request.height),
                size: size
            )
        case .echo:
            return nil
        }
    }
}
