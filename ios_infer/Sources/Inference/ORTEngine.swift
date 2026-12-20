import CoreVideo
import Foundation

#if ORT_AVAILABLE

/// ONNX Runtime 引擎（仅在 project-ort.yml 构建时编入，-DORT_AVAILABLE）。
/// 直接加载原版 81.6MB fp32 ONNX，运行时尝试挂 Core ML EP，失败则退回 CPU。
final class ORTEngine: InferenceEngine {
    private let core: ORTEngineCore
    private let post: YoloPostprocessor

    let inputSize: Int
    let name: String

    init(modelURL: URL, inputSize: Int = Proto.inputSize, numClasses: Int = 9) throws {
        self.inputSize = inputSize
        self.post = YoloPostprocessor(inputSize: inputSize, numClasses: numClasses)
        self.core = try ORTEngineCore(modelPath: modelURL.path, useCoreML: true)
        self.name = core.usingCoreML ? "ONNX Runtime (Core ML EP)" : "ONNX Runtime (CPU)"
    }

    func infer(pixelBuffer: CVPixelBuffer) throws -> [Detection] {
        let chw = PixelBufferTensor.rgbCHW(from: pixelBuffer, size: inputSize)
        let data = chw.withUnsafeBufferPointer { buffer -> Data in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count * MemoryLayout<Float>.size)
        }

        let shape: [NSNumber] = [
            NSNumber(value: 1),
            NSNumber(value: 3),
            NSNumber(value: inputSize),
            NSNumber(value: inputSize)
        ]
        guard let result = try core.run(withInput: data, shape: shape) as ORTEngineResult? else {
            throw InferenceError.failed("ONNX Runtime 无输出")
        }

        var tensors: [(values: [Float], shape: [Int])] = []
        for (index, tensor) in result.tensors.enumerated() {
            let shape = result.shapes[index].map { $0.intValue }
            let floats = tensor.withUnsafeBytes { raw -> [Float] in
                let count = raw.count / MemoryLayout<Float>.size
                let pointer = raw.bindMemory(to: Float.self)
                return Array(UnsafeBufferPointer(start: pointer, count: count))
            }
            tensors.append((floats, shape))
        }
        return post.decode(tensors: tensors)
    }
}

#endif
