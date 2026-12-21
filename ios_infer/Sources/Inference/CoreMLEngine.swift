import CoreML
import CoreVideo
import Foundation

/// Core ML 引擎：加载 coremltools 转换出的 Yolo320.mlpackage（编译后为 .mlmodelc）。
/// 输入既支持 ImageType（CVPixelBuffer），也支持 TensorType（1x3x320x320 NCHW）。
final class CoreMLEngine: InferenceEngine {
    private let model: MLModel
    private let inputName: String
    private let isImageInput: Bool
    private let inputShape: [Int]
    private let inputDataType: MLMultiArrayDataType
    private let post: YoloPostprocessor

    let inputSize: Int
    let name: String

    init?(modelURL: URL, inputSize: Int = Proto.inputSize, numClasses: Int = 9) {
        let config = MLModelConfiguration()
        // 允许系统把算子调度到 Neural Engine / GPU
        config.computeUnits = .all

        guard let loaded = try? MLModel(contentsOf: modelURL, configuration: config) else {
            return nil
        }
        guard let input = loaded.modelDescription.inputDescriptionsByName.first else {
            return nil
        }

        self.model = loaded
        self.inputName = input.key
        self.isImageInput = input.value.type == .image

        let constraint = input.value.multiArrayConstraint
        let shape = constraint?.shape.map { $0.intValue } ?? []
        // Core ML 能直接读到模型输入形状，以模型为准（设置值与模型不一致时不会白跑）。
        let side = (shape.count == 4 && shape[3] >= 64) ? shape[3] : inputSize
        self.inputShape = shape.isEmpty ? [1, 3, side, side] : shape
        self.inputDataType = constraint?.dataType ?? .float32
        self.inputSize = side
        self.post = YoloPostprocessor(inputSize: side, numClasses: numClasses)
        self.name = "Core ML"
    }

    func infer(pixelBuffer: CVPixelBuffer) throws -> [Detection] {
        let provider: MLFeatureProvider
        if isImageInput {
            provider = try MLDictionaryFeatureProvider(
                dictionary: [inputName: MLFeatureValue(pixelBuffer: pixelBuffer)]
            )
        } else {
            let chw = PixelBufferTensor.rgbCHW(from: pixelBuffer, size: inputSize)
            let array = try Self.makeArray(shape: inputShape, values: chw, dataType: inputDataType)
            provider = try MLDictionaryFeatureProvider(
                dictionary: [inputName: MLFeatureValue(multiArray: array)]
            )
        }

        let output = try model.prediction(from: provider)
        let tensors: [(values: [Float], shape: [Int])] = output.featureNames.compactMap { key in
            guard let array = output.featureValue(for: key)?.multiArrayValue else { return nil }
            return (Self.flatten(array), array.shape.map { $0.intValue })
        }
        guard !tensors.isEmpty else {
            throw InferenceError.failed("Core ML 输出无多数组")
        }
        return post.decode(tensors: tensors)
    }

    // MARK: - Helpers

    private static func makeArray(shape: [Int], values: [Float], dataType: MLMultiArrayDataType) throws -> MLMultiArray {
        let array = try MLMultiArray(shape: shape.map { NSNumber(value: $0) }, dataType: dataType)
        guard values.count <= array.count else {
            throw InferenceError.failed("输入元素数 \(values.count) 超过张量容量 \(array.count)")
        }

        switch dataType {
        case .float32:
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
            values.withUnsafeBufferPointer { source in
                guard let base = source.baseAddress else { return }
                pointer.update(from: base, count: values.count)
            }
        case .float64:
            let pointer = array.dataPointer.bindMemory(to: Double.self, capacity: array.count)
            for i in 0..<values.count { pointer[i] = Double(values[i]) }
        case .float16:
            let pointer = array.dataPointer.bindMemory(to: UInt16.self, capacity: array.count)
            for i in 0..<values.count { pointer[i] = Float16(values[i]).bitPattern }
        default:
            for i in 0..<values.count { array[i] = NSNumber(value: values[i]) }
        }
        return array
    }

    /// 统一把 float32 / float16 / float64 输出摊平成 [Float]。
    static func flatten(_ array: MLMultiArray) -> [Float] {
        let count = array.count
        switch array.dataType {
        case .float32:
            let pointer = array.dataPointer.bindMemory(to: Float.self, capacity: count)
            return Array(UnsafeBufferPointer(start: pointer, count: count))
        case .float64:
            let pointer = array.dataPointer.bindMemory(to: Double.self, capacity: count)
            return (0..<count).map { Float(pointer[$0]) }
        case .float16:
            let pointer = array.dataPointer.bindMemory(to: UInt16.self, capacity: count)
            return (0..<count).map { Float(Float16(bitPattern: pointer[$0])) }
        default:
            return (0..<count).map { array[$0].floatValue }
        }
    }
}
