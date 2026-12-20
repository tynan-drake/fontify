import Foundation
import CoreGraphics

/// How strongly each pixel differs from the background: 0 is background, 1 is the strongest ink.
/// Works the same for dark-on-light and light-on-dark text.
struct InkMask: Sendable {
    struct Box: Sendable, Equatable {
        var x0: Int
        var y0: Int
        var width: Int
        var height: Int
        var x1: Int { x0 + width }
        var y1: Int { y0 + height }
    }

    /// Coverage above which a pixel counts as part of a glyph.
    static let threshold: Float = 0.28

    let values: [Float]
    let width: Int
    let height: Int

    /// Returns `nil` when the region has no visible contrast.
    init?(buffer: PixelBuffer) {
        let w = buffer.width, h = buffer.height
        var border: [Double] = []
        border.reserveCapacity((w + h) * 2)
        for x in 0..<w {
            border.append(buffer.luminance(x: x, y: 0))
            border.append(buffer.luminance(x: x, y: h - 1))
        }
        for y in 0..<h {
            border.append(buffer.luminance(x: 0, y: y))
            border.append(buffer.luminance(x: w - 1, y: y))
        }
        border.sort()
        let background = border[border.count / 2]

        var diff = [Float](repeating: 0, count: w * h)
        var peak: Float = 0
        for y in 0..<h {
            for x in 0..<w {
                let d = Float(abs(buffer.luminance(x: x, y: y) - background))
                diff[y * w + x] = d
                peak = max(peak, d)
            }
        }
        guard peak > 0.08 else { return nil }
        for i in diff.indices { diff[i] = min(1, diff[i] / peak) }
        values = diff
        width = w
        height = h
    }

    func boundingBox(in region: Box? = nil) -> Box? {
        let r = region ?? Box(x0: 0, y0: 0, width: width, height: height)
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in max(0, r.y0)..<max(0, r.y0, min(height, r.y1)) {
            for x in max(0, r.x0)..<max(0, r.x0, min(width, r.x1)) where values[y * width + x] >= Self.threshold {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return nil }
        return Box(x0: minX, y0: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    func rowHasInk(_ y: Int, from x0: Int, to x1: Int) -> Bool {
        guard y >= 0, y < height else { return false }
        for x in max(0, x0)..<max(0, x0, min(width, x1)) where values[y * width + x] >= Self.threshold { return true }
        return false
    }

    /// Tight ink box of the text line lying in `rect`, which may clip ascenders or descenders:
    /// Vision's line boxes are approximate, so the box grows until it meets a blank row.
    func lineBox(near rect: CGRect) -> Box? {
        let x0 = max(0, Int(rect.minX.rounded(.down)) - 3)
        let x1 = min(width, Int(rect.maxX.rounded(.up)) + 3)
        var top = max(0, Int((rect.minY + rect.height * 0.25).rounded()))
        var bottom = min(height - 1, Int((rect.maxY - rect.height * 0.25).rounded()))
        guard x1 > x0, bottom >= top else { return nil }

        let reach = Int(rect.height * 0.6)
        let topLimit = max(0, top - reach), bottomLimit = min(height - 1, bottom + reach)
        // A one- or two-pixel gap is a dot or accent belonging to this line, not a new line.
        let gap = max(1, Int(rect.height * 0.14))
        while let next = (max(topLimit, top - gap)..<max(top, topLimit)).last(where: { rowHasInk($0, from: x0, to: x1) }) {
            top = next
        }
        while let next = ((bottom + 1)..<max(bottom + 1, min(bottomLimit, bottom + gap) + 1)).first(where: { rowHasInk($0, from: x0, to: x1) }) {
            bottom = next
        }
        return boundingBox(in: Box(x0: x0, y0: top, width: x1 - x0, height: bottom - top + 1))
    }
}
