import Foundation

/// 二进制协议定义。
///
/// 帧封装（TCP 9000）：
///   [ u32 大端 长度 N ][ N 字节消息体 ]
///   长度 N 只统计消息体，不含这 4 字节前缀；N 上限 `Proto.maxPayload`。
/// UDP 9000：无长度前缀，一个数据报 = 一条消息体。
///
/// 消息体字节序：全部小端（little-endian）。
///
/// 请求：magic "YOLO" + seq(u32) + ts_ms(u64) + w(u16) + h(u16) + fmt(u8) + len(u32) + payload
/// 响应：magic "RESP" + seq(u32) + ts_ms(u64) + infer_ms(u32) + count(u16) + count * 6 * f32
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

    /// 服务端固定输入边长。
    static let inputSize: Int = 320

    /// payload 编码格式。
    enum Format: UInt8 {
        case jpeg = 1
        case rgb888 = 2
        /// 纯连通性测试：payload 为空，服务端不回推理，只回空检测。
        case echo = 3
        /// 320x320 RGB565，小端，每像素 2 字节。
        case rgb565 = 4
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

extension Data {
    mutating func appendLE(_ v: UInt16) {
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

    var isEcho: Bool { format == .echo }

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
        guard w == UInt16(Proto.inputSize), h == UInt16(Proto.inputSize) else { return nil }

        let payload = Data(body[Proto.requestHeaderSize...])
        return InferRequest(seq: seq, tsMs: ts, width: w, height: h, format: fmt, payload: payload)
    }
}

// MARK: - 响应

struct InferResponse {
    let seq: UInt32
    /// 回填请求里的 ts_ms。
    let tsMs: UInt64
    let inferMs: UInt32
    let detections: [Detection]

    func encoded() -> Data {
        var d = Data(capacity: Proto.responseHeaderSize + detections.count * Proto.detectionSize)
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
        return d
    }

    static func decode(_ body: [UInt8]) -> InferResponse? {
        guard body.count >= Proto.responseHeaderSize else { return nil }
        guard Array(body[0..<4]) == Proto.responseMagic else { return nil }

        let seq = readU32(body, 4)
        let ts = readU64(body, 8)
        let inferMs = readU32(body, 16)
        let count = Int(readU16(body, 20))

        guard body.count == Proto.responseHeaderSize + count * Proto.detectionSize else { return nil }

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
        return InferResponse(seq: seq, tsMs: ts, inferMs: inferMs, detections: dets)
    }
}
