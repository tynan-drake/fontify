import Foundation
import CoreGraphics

/// Fast, immutable RGBA8 pixel buffer decoded from a CGImage (sRGB, premultipliedLast).
public struct PixelBuffer: Sendable {
    public let width: Int
    public let height: Int
    public let bytes: [UInt8] // width * height * 4 (R, G, B, A)

    public init?(cgImage: CGImage) {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return nil }

        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let ok = raw.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            guard let ctx = CGContext(
                data: base,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                return false
            }
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }

        guard ok else { return nil }
        self.width = w
        self.height = h
        self.bytes = raw
    }

    public init(width: Int, height: Int, bytes: [UInt8]) {
        self.width = width
        self.height = height
        self.bytes = bytes
    }

    @inline(__always)
    public func pixel(x: Int, y: Int) -> RGBAColor {
        let cx = min(max(x, 0), width - 1)
        let cy = min(max(y, 0), height - 1)
        let idx = (cy * width + cx) * 4
        let a = bytes[idx + 3]
        if a == 255 {
            return RGBAColor(r8: bytes[idx], g8: bytes[idx + 1], b8: bytes[idx + 2], a8: 255)
        } else if a == 0 {
            return RGBAColor(r: 0, g: 0, b: 0, a: 0)
        } else {
            // Un-premultiply
            let af = Double(a) / 255.0
            let r = min(Double(bytes[idx]) / 255.0 / af, 1.0)
            let g = min(Double(bytes[idx + 1]) / 255.0 / af, 1.0)
            let b = min(Double(bytes[idx + 2]) / 255.0 / af, 1.0)
            return RGBAColor(r: r, g: g, b: b, a: af)
        }
    }

    @inline(__always)
    public func luminance(x: Int, y: Int) -> Double {
        let cx = min(max(x, 0), width - 1)
        let cy = min(max(y, 0), height - 1)
        let idx = (cy * width + cx) * 4
        return (0.2126 * Double(bytes[idx]) + 0.7152 * Double(bytes[idx + 1]) + 0.0722 * Double(bytes[idx + 2])) / 255.0
    }

    public func cropped(to rect: CGRect) -> PixelBuffer? {
        let x0 = max(0, Int(rect.minX.rounded(.down)))
        let y0 = max(0, Int(rect.minY.rounded(.down)))
        let x1 = min(width, Int(rect.maxX.rounded(.up)))
        let y1 = min(height, Int(rect.maxY.rounded(.up)))
        let cw = x1 - x0
        let ch = y1 - y0
        guard cw > 0, ch > 0 else { return nil }

        var out = [UInt8](repeating: 0, count: cw * ch * 4)
        for row in 0..<ch {
            let srcStart = ((y0 + row) * width + x0) * 4
            let dstStart = row * cw * 4
            out.replaceSubrange(dstStart..<(dstStart + cw * 4), with: bytes[srcStart..<(srcStart + cw * 4)])
        }
        return PixelBuffer(width: cw, height: ch, bytes: out)
    }
}
