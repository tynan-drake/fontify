import Foundation
import CoreGraphics

/// Analyzes an element's rendered pixel region for background/foreground colors,
/// WCAG contrast, borders, and rounded corner radius.
public struct SurfaceAnalyzer: Sendable {
    public init() {}

    /// Analyzes a cropped element image (and optional exterior padding in pixels).
    /// - Parameters:
    ///   - buffer: Pixel buffer of the element (optionally padded by `outerMarginPx` on all sides).
    ///   - outerMarginPx: Number of extra exterior pixels included around the element rect (default 0).
    ///   - scaleFactor: Display scale factor (e.g. 2.0 for Retina, 3.0 for iPhone).
    public func analyze(
        buffer: PixelBuffer,
        outerMarginPx: Int = 0,
        scaleFactor: Double = 2.0
    ) -> SurfaceColorInfo {
        let m = max(0, outerMarginPx)
        let elemX0 = min(m, buffer.width - 1)
        let elemY0 = min(m, buffer.height - 1)
        let elemX1 = max(elemX0 + 1, buffer.width - m)
        let elemY1 = max(elemY0 + 1, buffer.height - m)
        let elemW = elemX1 - elemX0
        let elemH = elemY1 - elemY0

        guard elemW >= 2, elemH >= 2 else {
            let c = buffer.pixel(x: elemX0, y: elemY0)
            return SurfaceColorInfo(background: c)
        }

        // 1. Dominant background color (prefer interior perimeter inset away from borders/corners)
        let background = estimateBackgroundColor(
            buffer: buffer,
            x0: elemX0, y0: elemY0, x1: elemX1, y1: elemY1,
            scaleFactor: scaleFactor
        )

        // 2. Dominant foreground / text color (furthest high-density cluster from background)
        let foreground = estimateForegroundColor(
            buffer: buffer,
            x0: elemX0, y0: elemY0, x1: elemX1, y1: elemY1,
            background: background
        )

        // 3. Border detection along the 4 edges (center 50% of each edge to avoid rounded corners)
        let border = estimateBorder(
            buffer: buffer,
            x0: elemX0, y0: elemY0, x1: elemX1, y1: elemY1,
            background: background,
            scaleFactor: scaleFactor
        )

        // 4. Corner radius estimation
        let (radiusPt, radiusConfidence) = estimateCornerRadius(
            buffer: buffer,
            x0: elemX0, y0: elemY0, x1: elemX1, y1: elemY1,
            outerMarginPx: m,
            background: background,
            borderColor: border?.color,
            scaleFactor: scaleFactor
        )

        return SurfaceColorInfo(
            background: background,
            foreground: foreground,
            border: border,
            cornerRadiusPt: radiusPt,
            cornerRadiusConfidence: radiusConfidence
        )
    }

    // MARK: - Background Color

    private func estimateBackgroundColor(
        buffer: PixelBuffer,
        x0: Int, y0: Int, x1: Int, y1: Int,
        scaleFactor: Double
    ) -> RGBAColor {
        let w = x1 - x0
        let h = y1 - y0
        let inset = min(max(Int(round(3.0 * scaleFactor)), 2), min(w, h) / 4)

        var samples: [RGBAColor] = []
        samples.reserveCapacity(256)

        // Sample inner ring just inside any potential border, avoiding corners
        let cornerSkipX = max(inset, w / 6)
        let cornerSkipY = max(inset, h / 6)

        let stepX = max(1, (w - 2 * cornerSkipX) / 24)
        let stepY = max(1, (h - 2 * cornerSkipY) / 24)

        if w > 2 * cornerSkipX {
            var x = x0 + cornerSkipX
            while x < x1 - cornerSkipX {
                samples.append(buffer.pixel(x: x, y: min(y0 + inset, y1 - 1)))
                samples.append(buffer.pixel(x: x, y: max(y1 - 1 - inset, y0)))
                x += stepX
            }
        }
        if h > 2 * cornerSkipY {
            var y = y0 + cornerSkipY
            while y < y1 - cornerSkipY {
                samples.append(buffer.pixel(x: min(x0 + inset, x1 - 1), y: y))
                samples.append(buffer.pixel(x: max(x1 - 1 - inset, x0), y: y))
                y += stepY
            }
        }

        // Also sample interior grid sparsely so pure text/solid fills still dominate
        let gStepX = max(1, w / 12)
        let gStepY = max(1, h / 12)
        var gy = y0 + inset
        while gy < y1 - inset {
            var gx = x0 + inset
            while gx < x1 - inset {
                samples.append(buffer.pixel(x: gx, y: gy))
                gx += gStepX
            }
            gy += gStepY
        }

        if samples.isEmpty {
            return buffer.pixel(x: x0 + w / 2, y: y0 + h / 2)
        }

        return dominantClusterColor(from: samples)
    }

    // MARK: - Foreground / Text Color

    private func estimateForegroundColor(
        buffer: PixelBuffer,
        x0: Int, y0: Int, x1: Int, y1: Int,
        background: RGBAColor
    ) -> RGBAColor? {
        let w = x1 - x0
        let h = y1 - y0
        let padX = min(max(w / 14, 1), 6)
        let padY = min(max(h / 14, 1), 6)
        let ix0 = min(x0 + padX, x1 - 1)
        let iy0 = min(y0 + padY, y1 - 1)
        let ix1 = max(ix0 + 1, x1 - padX)
        let iy1 = max(iy0 + 1, y1 - padY)

        let stepX = max(1, (ix1 - ix0) / 80)
        let stepY = max(1, (iy1 - iy0) / 80)

        var candidates: [(color: RGBAColor, distSq: Double)] = []
        var maxDistSq: Double = 0

        var y = iy0
        while y < iy1 {
            var x = ix0
            while x < ix1 {
                let c = buffer.pixel(x: x, y: y)
                let d2 = c.perceptualDistanceSquared(to: background)
                if d2 > 0.035 {
                    candidates.append((c, d2))
                    if d2 > maxDistSq { maxDistSq = d2 }
                }
                x += stepX
            }
            y += stepY
        }

        guard !candidates.isEmpty else { return nil }

        // Prefer core glyph pixels (high distance from background) over anti-aliased fringe pixels
        let threshold = max(0.05, maxDistSq * 0.62)
        let strong = candidates.filter { $0.distSq >= threshold }.map { $0.color }
        guard !strong.isEmpty else { return nil }

        return dominantClusterColor(from: strong)
    }

    // MARK: - Border Detection

    private func estimateBorder(
        buffer: PixelBuffer,
        x0: Int, y0: Int, x1: Int, y1: Int,
        background: RGBAColor,
        scaleFactor: Double
    ) -> BorderInfo? {
        let w = x1 - x0
        let h = y1 - y0
        guard w >= 12, h >= 12 else { return nil }

        let maxBorderPx = min(max(Int(round(4.0 * scaleFactor)), 4), min(w, h) / 6)

        // Check thickness along middle 40% of each of the 4 sides
        func measureEdge(samples: (Int) -> [RGBAColor]) -> (thickness: Int, color: RGBAColor)? {
            var firstColor: RGBAColor?
            var thickness = 0
            for depth in 0..<maxBorderPx {
                let rowColors = samples(depth)
                guard !rowColors.isEmpty else { break }
                let dominant = dominantClusterColor(from: rowColors)
                // Must be uniform along the edge and distinct from interior background
                let matchingCount = rowColors.filter { $0.perceptualDistanceSquared(to: dominant) < 0.015 }.count
                let uniformity = Double(matchingCount) / Double(rowColors.count)
                let distFromBg = dominant.perceptualDistanceSquared(to: background)

                if uniformity >= 0.72 && distFromBg >= 0.012 {
                    if let fc = firstColor {
                        if dominant.perceptualDistanceSquared(to: fc) < 0.03 {
                            thickness += 1
                        } else {
                            break
                        }
                    } else {
                        firstColor = dominant
                        thickness = 1
                    }
                } else {
                    break
                }
            }
            guard thickness > 0, let color = firstColor else { return nil }
            return (thickness, color)
        }

        let xMidStart = x0 + (w * 3) / 10
        let xMidEnd = x1 - (w * 3) / 10
        let yMidStart = y0 + (h * 3) / 10
        let yMidEnd = y1 - (h * 3) / 10
        let stepX = max(1, (xMidEnd - xMidStart) / 16)
        let stepY = max(1, (yMidEnd - yMidStart) / 16)

        let top = measureEdge { d in
            stride(from: xMidStart, to: xMidEnd, by: stepX).map { buffer.pixel(x: $0, y: y0 + d) }
        }
        let bottom = measureEdge { d in
            stride(from: xMidStart, to: xMidEnd, by: stepX).map { buffer.pixel(x: $0, y: y1 - 1 - d) }
        }
        let left = measureEdge { d in
            stride(from: yMidStart, to: yMidEnd, by: stepY).map { buffer.pixel(x: x0 + d, y: $0) }
        }
        let right = measureEdge { d in
            stride(from: yMidStart, to: yMidEnd, by: stepY).map { buffer.pixel(x: x1 - 1 - d, y: $0) }
        }

        let detected = [top, bottom, left, right].compactMap { $0 }
        guard detected.count >= 3 else { return nil }

        // Ensure sides agree on border color
        let refColor = detected[0].color
        let consistent = detected.filter { $0.color.perceptualDistanceSquared(to: refColor) < 0.035 }
        guard consistent.count >= 3 else { return nil }

        let medianThicknessPx = consistent.map(\.thickness).sorted()[consistent.count / 2]
        let widthPt = max(0.5, (Double(medianThicknessPx) / scaleFactor * 2.0).rounded() / 2.0)
        let confidence = consistent.count == 4 ? 0.88 : 0.72
        return BorderInfo(color: refColor, widthPt: widthPt, confidence: .estimated(confidence))
    }

    // MARK: - Corner Radius Estimation

    private func estimateCornerRadius(
        buffer: PixelBuffer,
        x0: Int, y0: Int, x1: Int, y1: Int,
        outerMarginPx: Int,
        background: RGBAColor,
        borderColor: RGBAColor?,
        scaleFactor: Double
    ) -> (Double?, MeasurementConfidence?) {
        let w = x1 - x0
        let h = y1 - y0
        let maxR = min(w, h) / 2
        guard maxR >= 4 else { return (nil, nil) }

        // Determine exterior color at corners (either outside margin or exact corner pixel)
        let cornerColors: [RGBAColor] = [
            buffer.pixel(x: x0, y: y0),
            buffer.pixel(x: x1 - 1, y: y0),
            buffer.pixel(x: x0, y: y1 - 1),
            buffer.pixel(x: x1 - 1, y: y1 - 1)
        ]

        // Check if corner pixels look like an exterior background distinct from element surface
        let surfaceRef = borderColor ?? background
        let distinctCorners = cornerColors.filter {
            $0.perceptualDistanceSquared(to: background) > 0.015 &&
            $0.perceptualDistanceSquared(to: surfaceRef) > 0.012
        }

        if distinctCorners.isEmpty {
            // Sharp 0pt corners if outer margin shows a distinct exterior color right outside the box
            if outerMarginPx >= 2 {
                let outsideTop = buffer.pixel(x: x0 + w / 2, y: max(0, y0 - 2))
                if outsideTop.perceptualDistanceSquared(to: background) > 0.015 {
                    return (0.0, .estimated(0.85))
                }
            }
            return (nil, nil)
        }

        let exteriorColor = dominantClusterColor(from: distinctCorners)

        // For each of the 4 corners, scan diagonally inward until we hit the element surface.
        // For a circle of radius R inscribed in a corner: diagonal distance d from corner vertex to arc is R * (sqrt(2) - 1).
        // Therefore R ≈ d / (sqrt(2) - 1) = d * 2.41421356.
        let sqrt2Minus1 = 2.0.squareRoot() - 1.0
        var cornerRadiiPx: [Double] = []

        let corners: [(startX: Int, startY: Int, dx: Int, dy: Int)] = [
            (x0, y0, 1, 1),
            (x1 - 1, y0, -1, 1),
            (x0, y1 - 1, 1, -1),
            (x1 - 1, y1 - 1, -1, -1)
        ]

        for c in corners {
            var hitStep: Int?
            for step in 0..<maxR {
                let px = c.startX + c.dx * step
                let py = c.startY + c.dy * step
                let col = buffer.pixel(x: px, y: py)
                let dExt = col.perceptualDistanceSquared(to: exteriorColor)
                let dSurf = min(
                    col.perceptualDistanceSquared(to: background),
                    borderColor.map { col.perceptualDistanceSquared(to: $0) } ?? Double.infinity
                )
                if dSurf < dExt {
                    hitStep = step
                    break
                }
            }

            if let step = hitStep, step > 0 {
                // Distance along diagonal in pixels is step * sqrt(2)
                let diagDist = Double(step) * 2.0.squareRoot()
                let rPx = diagDist / sqrt2Minus1
                if rPx <= Double(maxR) * 1.15 {
                    cornerRadiiPx.append(min(rPx, Double(maxR)))
                }
            }
        }

        guard cornerRadiiPx.count >= 2 else { return (nil, nil) }

        let sorted = cornerRadiiPx.sorted()
        let medianPx = sorted[sorted.count / 2]
        let spread = (sorted.last ?? medianPx) - (sorted.first ?? medianPx)
        let consistency = max(0.35, min(0.92, 1.0 - (spread / max(medianPx * 2.0, 8.0))))
        let radiusPt = (medianPx / scaleFactor).rounded()

        return (radiusPt, .estimated(consistency))
    }

    // MARK: - Quantized Mode Clustering

    private func dominantClusterColor(from samples: [RGBAColor]) -> RGBAColor {
        // Quantize to 5-bit per channel (32 bins) and average the winning bin's exact RGB values
        struct Bucket {
            var count: Int = 0
            var rSum: Double = 0
            var gSum: Double = 0
            var bSum: Double = 0
            var aSum: Double = 0
        }

        var buckets: [Int: Bucket] = [:]
        buckets.reserveCapacity(min(samples.count, 128))

        for c in samples {
            let rq = min(31, Int(c.r * 31.0))
            let gq = min(31, Int(c.g * 31.0))
            let bq = min(31, Int(c.b * 31.0))
            let key = (rq << 10) | (gq << 5) | bq
            var b = buckets[key] ?? Bucket()
            b.count += 1
            b.rSum += c.r
            b.gSum += c.g
            b.bSum += c.b
            b.aSum += c.a
            buckets[key] = b
        }

        guard let best = buckets.values.max(by: { $0.count < $1.count }), best.count > 0 else {
            return samples[0]
        }

        let n = Double(best.count)
        return RGBAColor(r: best.rSum / n, g: best.gSum / n, b: best.bSum / n, a: best.aSum / n)
    }
}
