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

/// 引擎工厂：优先 ONNX Runtime（编译了 ORT 版本时），否则 Core ML，最后空引擎。
///
/// 模型优先顺序：
/// 1. 用户从「导入模型」放进 `Documents/models/current.onnx` 的文件（推荐，IPA 不含模型）
/// 2. 历史行为：App Bundle 根目录 / Models 子目录
/// 3. 历史行为：`Documents/` 根目录
enum InferenceSetup {
    struct Result {
        let engine: InferenceEngine?
        let name: String
        let detail: String
        /// 引擎实际使用的输入边长（Core ML 会以模型描述为准，可能与设置不同）。
        let inputSize: Int
    }

    static func make(
        inputSize: Int = InputSizeStore.shared.value,
        numClasses: Int = ClassCatalog.count
    ) -> Result {
        var notes: [String] = []
        // 用户导入的模型（Documents/models/current.*），没有则为 nil。
        let imported = ModelStore.shared.current()?.url

        #if ORT_AVAILABLE
        if let url = onnxURL(preferred: imported) {
            do {
                let engine = try ORTEngine(modelURL: url, inputSize: inputSize, numClasses: numClasses)
                return Result(
                    engine: engine,
                    name: engine.name,
                    detail: "\(url.lastPathComponent) · \(ModelStore.sizeText(of: url)) · 输入 \(inputSize)×\(inputSize)",
                    inputSize: inputSize
                )
            } catch {
                notes.append("ORT 加载失败(\(url.lastPathComponent)): \(error.localizedDescription)")
            }
        } else {
            notes.append("未导入模型：请点「导入模型」选择 .onnx")
        }
        #endif

        if let url = coreMLURL(preferred: imported) {
            if let engine = CoreMLEngine(modelURL: url, inputSize: inputSize, numClasses: numClasses) {
                return Result(
                    engine: engine,
                    name: engine.name,
                    detail: "\(url.lastPathComponent) · \(ModelStore.sizeText(of: url)) · 输入 \(engine.inputSize)×\(engine.inputSize)",
                    inputSize: engine.inputSize
                )
            }
            notes.append("Core ML 加载失败: \(url.lastPathComponent)")
        }

        notes.append("没有模型时只回空结果，协议链路仍可自测")
        return Result(engine: nil, name: "未加载模型", detail: notes.joined(separator: " · "), inputSize: inputSize)
    }

    private static func onnxURL(preferred: URL?) -> URL? {
        if let preferred, preferred.pathExtension.lowercased() == "onnx" {
            return preferred
        }
        return bundledModel(extensions: ["onnx"])
    }

    private static func coreMLURL(preferred: URL?) -> URL? {
        if let preferred, preferred.pathExtension.lowercased() == "mlmodelc" {
            return preferred
        }
        return bundledModel(extensions: ["mlmodelc"])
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
    private let filter = ClassFilterStore.shared
    private let control = ControlEngine.shared
    /// 画面全局运动观测：只写日志，不参与控制。
    private let viewMotion = ViewMotion()
    /// 引擎与 EP Session 在 InferCore 生命周期内常驻；这里只跳过首帧预热统计。
    private var completedInferences = 0
    private let counterLock = NSLock()

    /// 每解码出一帧 320x320 ROI 就回调（推理队列线程），供界面回显画面与检测框。
    var onPreview: ((CVPixelBuffer, [Detection]) -> Void)?
    /// fmt=5 请求每帧的控制结果回调，供界面调试区显示。
    var onControl: ((ControlResult) -> Void)?
    /// 推理失败（例如模型输入边长与当前设置不一致），只用于界面提示。
    var onInferError: ((String) -> Void)?

    init(engine: InferenceEngine?) {
        self.engine = engine
    }

    var hasEngine: Bool { engine != nil }
    var engineName: String { engine?.name ?? "未加载模型" }

    func respond(_ request: InferRequest) -> InferResponse {
        let wantsControl = request.format.wantsControl
        var detections: [Detection] = []
        var inferMs: UInt32 = 0
        var viewShift: ViewShift?

        if let pixelBuffer = Self.pixelBuffer(for: request) {
            if let engine {
                let start = DispatchTime.now()
                var raw: [Detection] = []
                do {
                    raw = try engine.infer(pixelBuffer: pixelBuffer)
                } catch {
                    // 尺寸不一致（模型 416 但设置 320）等错误抛给界面，
                    // 避免出现"链路通、infer_ms 正常、但一直 0 框"却查不到原因。
                    onInferError?(error.localizedDescription)
                }
                let elapsed = TimeUtil.msSince(start)

                counterLock.lock()
                let isWarmup = completedInferences == 0
                completedInferences += 1
                counterLock.unlock()

                // 类目过滤只发生在推理之后：模型仍然完整推理，未勾选类目不回包、不上屏。
                // 控制区的「类目过滤」总开关关闭时，回包与上屏都使用模型全部输出，便于排查漏检。
                detections = control.classFilterEnabled ? filter.filter(raw) : raw
                onPreview?(pixelBuffer, detections)
                inferMs = isWarmup ? 0 : UInt32(max(0, elapsed.rounded()))
            } else {
                // 没有模型也要把画面回显出来，方便核对链路。
                onPreview?(pixelBuffer, [])
            }
            // 拿到框之后测画面全局运动（框外区域做块匹配，框内的目标不参与）。
            viewShift = viewMotion.update(
                pixelBuffer: pixelBuffer,
                ignoring: detections,
                inputSize: InputSizeStore.shared.value
            )
        }

        guard wantsControl else {
            return InferResponse(
                seq: request.seq,
                tsMs: request.tsMs,
                inferMs: inferMs,
                detections: detections
            )
        }

        // 控制结果始终附在 fmt=5 回包尾部：控制关闭时 dx/dy 为 0，只带原始框。
        let nowMs = Date().timeIntervalSinceReferenceDate * 1000
        let result = control.evaluate(detections: detections, nowMs: nowMs)
        // 观测日志：记「输入 + 参数 + 输出」，不参与控制，也不改回包内容。
        FrameLog.shared.record(
            seq: request.seq,
            nowMs: nowMs,
            inferMs: inferMs,
            detections: detections,
            result: result,
            settings: control.settings,
            debug: control.debug,
            motion: viewShift,
            measuredMX: viewMotion.accumX,
            measuredMY: viewMotion.accumY
        )
        onControl?(result)
        return InferResponse(
            seq: request.seq,
            tsMs: request.tsMs,
            inferMs: inferMs,
            detections: detections,
            control: result
        )
    }

    private static func pixelBuffer(for request: InferRequest) -> CVPixelBuffer? {
        let size = InputSizeStore.shared.value
        switch request.format {
        case .jpeg, .jpegWithControl:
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
