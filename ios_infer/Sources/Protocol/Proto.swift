import Foundation

/// 二进制协议定义。
///
/// 帧封装（TCP 9000）：
///   [ u32 大端 长度 N ][ N 字节消息体 ]
///   长度 N 只统计消息体，不含这 4 字节前缀；N 上限 `Proto.maxPayload`。
///
/// 消息体字节序：全部小端（little-endian）。
///
/// 请求：magic "YOLO" + seq(u32) + ts_ms(u64) + w(u16) + h(u16) + fmt(u8) + len(u32) + payload
/// 响应：magic "RESP" + seq(u32) + ts_ms(u64) + infer_ms(u32) + count(u16) + count * 6 * f32
///       fmt=5 时在检测框之后追加 40 字节 CTRL 控制块（见 `ControlResult`）。
enum Proto {
    /// "YOLO"
    static let requestMagic: [UInt8] = [0x59, 0x4F, 0x4C, 0x4F]
    /// "RESP"
    static let responseMagic: [UInt8] = [0x52, 0x45, 0x53, 0x50]

    /// 4 + 4 + 8 + 2 + 2 + 1 + 4
    static let requestHeaderSize = 25
    /// 4 + 4 + 8 + 4 + 2
    static let responseHeaderSize = 22
    /// 每个检测：x1,y1,x2,y2,score,class_id 共 6 个 f32
    static let detectionSize = 24

    /// 单条消息体上限，防御性限制，避免异常长度导致内存暴涨。
    static let maxPayload = 8 * 1024 * 1024

    /// 默认输入边长（原版模型）。实际生效值见 `InputSizeStore`，支持 320 / 416 切换。
    static let inputSize: Int = 320

    /// payload 编码格式。
    enum Format: UInt8 {
        case jpeg = 1
        case rgb888 = 2
        /// 兼容旧客户端的连通性测试包：不做推理，回空结果。
        case echo = 3
        /// 320x320 RGB565，小端，每像素 2 字节。
        case rgb565 = 4
        /// 与 `.jpeg` 完全相同的输入，额外要求回包尾部附带 CTRL 控制块。
        /// 旧客户端（1/2/4）回包不带 CTRL，完全不受影响。
        case jpegWithControl = 5

        /// 该格式是否要求回包附带控制结果。
        var wantsControl: Bool { self == .jpegWithControl }
    }
}

// MARK: - 小端读写

@inline(__always)
func readU16(_ b: [UInt8], _ o: Int) -> UInt16 {
    UInt16(b[o]) | (UInt16(b[o + 1]) << 8)
}

@inline(__always)
func readU32(_ b: [UInt8], _ o: Int) -> UInt32 {
    UInt32(b[o])
        | (UInt32(b[o + 1]) << 8)
        | (UInt32(b[o + 2]) << 16)
        | (UInt32(b[o + 3]) << 24)
}

@inline(__always)
func readU64(_ b: [UInt8], _ o: Int) -> UInt64 {
    UInt64(readU32(b, o)) | (UInt64(readU32(b, o + 4)) << 32)
}

@inline(__always)
func readF32(_ b: [UInt8], _ o: Int) -> Float {
    Float(bitPattern: readU32(b, o))
}

@inline(__always)
func readI32(_ b: [UInt8], _ o: Int) -> Int32 {
    Int32(bitPattern: readU32(b, o))
}

extension Data {
    mutating func appendLE(_ v: UInt16) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: Int32) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: UInt32) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: UInt64) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ v: Float) {
        var x = v.bitPattern.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }
}

// MARK: - 请求

struct InferRequest {
    let seq: UInt32
    /// 发送端时间戳（毫秒）。服务端原样回填，客户端据此算 RTT，无需两端时钟同步。
    let tsMs: UInt64
    let width: UInt16
    let height: UInt16
    let format: Proto.Format
    let payload: Data

    func encoded() -> Data {
        var d = Data(capacity: Proto.requestHeaderSize + payload.count)
        d.append(contentsOf: Proto.requestMagic)
        d.appendLE(seq)
        d.appendLE(tsMs)
        d.appendLE(width)
        d.appendLE(height)
        d.append(format.rawValue)
        d.appendLE(UInt32(payload.count))
        d.append(payload)
        return d
    }

    /// 解析一条完整消息体（不含 TCP 长度前缀）。
    static func decode(_ body: [UInt8]) -> InferRequest? {
        guard body.count >= Proto.requestHeaderSize else { return nil }
        guard Array(body[0..<4]) == Proto.requestMagic else { return nil }

        let seq = readU32(body, 4)
        let ts = readU64(body, 8)
        let w = readU16(body, 16)
        let h = readU16(body, 18)
        let fmtRaw = body[20]
        let len = readU32(body, 21)

        guard Int(len) == body.count - Proto.requestHeaderSize else { return nil }
        guard len <= UInt32(Proto.maxPayload) else { return nil }
        guard let fmt = Proto.Format(rawValue: fmtRaw) else { return nil }
        // 帧边长必须与模型输入边长一致（320 或 416，见 InputSizeStore）。
        let expected = UInt16(InputSizeStore.shared.value)
        guard w == expected, h == expected else { return nil }

        let payload = Data(body[Proto.requestHeaderSize...])
        return InferRequest(seq: seq, tsMs: ts, width: w, height: h, format: fmt, payload: payload)
    }
}

// MARK: - 控制结果（fmt=5 回包尾部）

/// iOS 侧算好的控制结果，40 字节固定块，紧跟检测框数组之后。
///
/// ```
/// 偏移 0  4  "CTRL"
/// 偏移 4  1  ver = 1
/// 偏移 5  1  flags（bit0 控制开启 / bit1 有目标 / bit2 使用预测 / bit3 锁定中 / bit4 本包带有效位移）
/// 偏移 6  2  保留（0）
/// 偏移 8  4  i32 targetIndex：目标在 detections 里的下标，-1 表示无目标
/// 偏移 12 4  f32 cx       目标中心 X（320 空间）
/// 偏移 16 4  f32 cy       目标中心 Y
/// 偏移 20 4  f32 dx       crosshairX - cx，经死区/曲线/kp/限幅/平滑处理后的位移
/// 偏移 24 4  f32 dy       crosshairY - cy
/// 偏移 28 4  f32 crosshairX
/// 偏移 32 4  f32 crosshairY
/// 偏移 36 4  保留（0）
/// ```
///
/// 目标框原始坐标（x1/y1/x2/y2/class_id/conf）直接用 `targetIndex` 去 detections 里取，
/// 控制关闭时本块仍然存在，但 `flags` 无 bit0/bit4，`dx = dy = 0`。
struct ControlResult {
    var flags: UInt8
    var targetIndex: Int32
    var cx: Float
    var cy: Float
    var dx: Float
    var dy: Float
    var crosshairX: Float
    var crosshairY: Float

    static let magic: [UInt8] = [0x43, 0x54, 0x52, 0x4C] // "CTRL"
    static let version: UInt8 = 1
    static let size = 40

    enum Flag {
        /// 控制总开关打开。
        static let controlEnabled: UInt8 = 1 << 0
        /// 本帧选出了目标。
        static let hasTarget: UInt8 = 1 << 1
        /// dx/dy 使用了预测补偿。
        static let prediction: UInt8 = 1 << 2
        /// 处于锁定保持状态。
        static let locked: UInt8 = 1 << 3
        /// 本包带有效位移（dx/dy 可执行）。
        static let displacement: UInt8 = 1 << 4
    }

    var controlEnabled: Bool { flags & Flag.controlEnabled != 0 }
    var hasTarget: Bool { flags & Flag.hasTarget != 0 }
    var usedPrediction: Bool { flags & Flag.prediction != 0 }
    var isLocked: Bool { flags & Flag.locked != 0 }
    var hasDisplacement: Bool { flags & Flag.displacement != 0 }

    /// 无目标 / 控制关闭时使用。
    static func idle(crosshairX: Float, crosshairY: Float, controlEnabled: Bool) -> ControlResult {
        ControlResult(
            flags: controlEnabled ? Flag.controlEnabled : 0,
            targetIndex: -1,
            cx: 0,
            cy: 0,
            dx: 0,
            dy: 0,
            crosshairX: crosshairX,
            crosshairY: crosshairY
        )
    }

    func encode(into d: inout Data) {
        d.append(contentsOf: ControlResult.magic)
        d.append(ControlResult.version)
        d.append(flags)
        d.appendLE(UInt16(0))
        d.appendLE(targetIndex)
        d.appendLE(cx)
        d.appendLE(cy)
        d.appendLE(dx)
        d.appendLE(dy)
        d.appendLE(crosshairX)
        d.appendLE(crosshairY)
        d.appendLE(UInt32(0))
    }

    static func decode(_ b: [UInt8], _ o: Int) -> ControlResult? {
        guard b.count >= o + size else { return nil }
        guard Array(b[o..<(o + 4)]) == magic, b[o + 4] == version else { return nil }
        return ControlResult(
            flags: b[o + 5],
            targetIndex: readI32(b, o + 8),
            cx: readF32(b, o + 12),
            cy: readF32(b, o + 16),
            dx: readF32(b, o + 20),
            dy: readF32(b, o + 24),
            crosshairX: readF32(b, o + 28),
            crosshairY: readF32(b, o + 32)
        )
    }
}

// MARK: - 响应

struct InferResponse {
    let seq: UInt32
    /// 回填请求里的 ts_ms。
    let tsMs: UInt64
    let inferMs: UInt32
    let detections: [Detection]
    /// 仅 fmt=5 回包携带；旧格式为 nil，回包字节与旧版完全一致。
    var control: ControlResult? = nil

    func encoded() -> Data {
        let capacity = Proto.responseHeaderSize
            + detections.count * Proto.detectionSize
            + (control == nil ? 0 : ControlResult.size)
        var d = Data(capacity: capacity)
        d.append(contentsOf: Proto.responseMagic)
        d.appendLE(seq)
        d.appendLE(tsMs)
        d.appendLE(inferMs)
        d.appendLE(UInt16(detections.count))
        for det in detections {
            d.appendLE(det.x1)
            d.appendLE(det.y1)
            d.appendLE(det.x2)
            d.appendLE(det.y2)
            d.appendLE(det.score)
            d.appendLE(Float(det.classId))
        }
        if let control {
            control.encode(into: &d)
        }
        return d
    }

    static func decode(_ body: [UInt8]) -> InferResponse? {
        guard body.count >= Proto.responseHeaderSize else { return nil }
        guard Array(body[0..<4]) == Proto.responseMagic else { return nil }

        let seq = readU32(body, 4)
        let ts = readU64(body, 8)
        let inferMs = readU32(body, 16)
        let count = Int(readU16(body, 20))

        let base = Proto.responseHeaderSize + count * Proto.detectionSize
        // 旧格式（无 CTRL）与 fmt=5 格式（带 40 字节 CTRL）都接受。
        guard body.count == base || body.count == base + ControlResult.size else { return nil }

        var dets: [Detection] = []
        dets.reserveCapacity(count)
        for i in 0..<count {
            let o = Proto.responseHeaderSize + i * Proto.detectionSize
            dets.append(
                Detection(
                    x1: readF32(body, o),
                    y1: readF32(body, o + 4),
                    x2: readF32(body, o + 8),
                    y2: readF32(body, o + 12),
                    score: readF32(body, o + 16),
                    classId: Int(readF32(body, o + 20))
                )
            )
        }

        var control: ControlResult?
        if body.count == base + ControlResult.size {
            guard let decoded = ControlResult.decode(body, base) else { return nil }
            control = decoded
        }
        return InferResponse(seq: seq, tsMs: ts, inferMs: inferMs, detections: dets, control: control)
    }
}
