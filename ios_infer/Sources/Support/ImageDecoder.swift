import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UIKit

/// 把 JPEG / RGB888 / RGB565 转成 320x320 BGRA CVPixelBuffer，供 Core ML 与 ORT 使用。
enum ImageDecoder {
    static func makePixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        return status == kCVReturnSuccess ? pb : nil
    }

    static func pixelBuffer(fromJPEG data: Data, size: Int) -> CVPixelBuffer? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }
        return pixelBuffer(from: cg, size: size)
    }

    static func pixelBuffer(fromRGB data: Data, width: Int, height: Int, size: Int) -> CVPixelBuffer? {
        guard width == size, height == size, data.count >= width * height * 3,
              let pb = makePixelBuffer(width: size, height: size)
        else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        return data.withUnsafeBytes { raw -> CVPixelBuffer? in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            for y in 0..<size {
                let srcRow = src + y * width * 3
                let dstRow = dst + y * bytesPerRow
                for x in 0..<size {
                    dstRow[x * 4] = srcRow[x * 3 + 2]
                    dstRow[x * 4 + 1] = srcRow[x * 3 + 1]
                    dstRow[x * 4 + 2] = srcRow[x * 3]
                    dstRow[x * 4 + 3] = 255
                }
            }
            return pb
        }
    }

    static func pixelBuffer(fromRGB565 data: Data, width: Int, height: Int, size: Int) -> CVPixelBuffer? {
        guard width == size, height == size, data.count >= width * height * 2,
              let pb = makePixelBuffer(width: size, height: size)
        else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let dst = base.assumingMemoryBound(to: UInt8.self)
        return data.withUnsafeBytes { raw -> CVPixelBuffer? in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
            for y in 0..<size {
                let srcRow = src + y * width * 2
                let dstRow = dst + y * bytesPerRow
                for x in 0..<size {
                    let value = UInt16(srcRow[x * 2]) | (UInt16(srcRow[x * 2 + 1]) << 8)
                    let r = UInt8((value >> 11) & 0x1F)
                    let g = UInt8((value >> 5) & 0x3F)
                    let b = UInt8(value & 0x1F)
                    dstRow[x * 4] = (b << 3) | (b >> 2)
                    dstRow[x * 4 + 1] = (g << 2) | (g >> 4)
                    dstRow[x * 4 + 2] = (r << 3) | (r >> 2)
                    dstRow[x * 4 + 3] = 255
                }
            }
            return pb
        }
    }

    static func pixelBuffer(from cg: CGImage, size: Int) -> CVPixelBuffer? {
        guard let pb = makePixelBuffer(width: size, height: size) else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: base,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: size, height: size))
        return pb
    }

    /// BGRA pixelBuffer -> CGImage，用于在 iPhone 界面回显 320x320 ROI 原画面。
    static func cgImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard width > 0, height > 0, bytesPerRow > 0 else { return nil }

        let data = Data(bytes: base, count: bytesPerRow * height)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        )
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}

/// BGRA pixelBuffer -> NCHW RGB float(0~1)，供 Core ML 多数组输入 / ONNX Runtime 使用。
enum PixelBufferTensor {
    static func rgbCHW(from pixelBuffer: CVPixelBuffer, size: Int) -> [Float] {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return []
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let plane = size * size
        var out = [Float](repeating: 0, count: 3 * plane)
        let ptr = base.assumingMemoryBound(to: UInt8.self)

        for y in 0..<size {
            let row = ptr + y * bytesPerRow
            for x in 0..<size {
                let p = row + x * 4
                let b = Float(p[0])
                let g = Float(p[1])
                let r = Float(p[2])
                let idx = y * size + x
                out[idx] = r / 255.0
                out[plane + idx] = g / 255.0
                out[2 * plane + idx] = b / 255.0
            }
        }
        return out
    }
}
