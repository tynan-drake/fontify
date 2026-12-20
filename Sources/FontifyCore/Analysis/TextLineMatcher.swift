import Foundation
import CoreGraphics
import CoreText
import Accelerate

/// Identifies a font by drawing the known text in every candidate face and comparing the pixels.
///
/// The text is nearly always known (Accessibility supplies it, or OCR reads it), and macOS apps,
/// Chromium included, rasterize glyphs through CoreText. Redrawing the same line at the same size
/// therefore reproduces the original almost exactly in the right font, and visibly not in others.
///
/// Every face gets one cheap comparison; the best go on to a sub-pixel alignment search. Geometry
/// only rules out sizes that cannot fit. It never ranks, because ink edges are good to about a
/// pixel and ranking on them discards the right font.
final class TextLineMatcher: Sendable {
    struct Query {
        let ink: InkMask
        let box: InkMask.Box
        var text: String
        /// Pixels per point.
        let scale: Double
        /// Size reported by the app, when there is one.
        var knownSize: Double?
        /// Slant reported by the app, when there is one.
        var knownItalic: Bool?
        /// Score bonus by family, for fonts the app is known to ship or use.
        var familyBonus: [String: Double] = [:]
    }

    struct Match: Sendable {
        let face: FontFace
        let size: Double
        let trackingEm: Double
        /// Pixel correlation with the candidate, 0...1, before any bonus.
        let similarity: Double
        let rank: Double
    }

    private struct Hypothesis: Sendable {
        let face: FontFace
        let size: Double
        let tracking: Double
        let line: ShapedLine
    }

    /// Text laid out in one face and size. Laid out once per candidate and drawn glyph by glyph:
    /// `CTLineDraw` takes a process-wide lock, which serializes the thousands of draws per match.
    private struct ShapedLine: @unchecked Sendable {
        private struct Run {
            let font: CGFont
            let size: CGFloat
            let glyphs: [CGGlyph]
            let positions: [CGPoint]
        }

        private let runs: [Run]
        /// Ink extent in points.
        let bounds: CGRect

        /// `nil` if the face lacks any of the characters.
        init?(_ text: String, face: FontFace, size: Double, tracking: Double) {
            let (font, scale) = face.font.layout(size: size)
            let units = Array(text.utf16)
            var unused = [CGGlyph](repeating: 0, count: units.count)
            guard CTFontGetGlyphsForCharacters(font, units, &unused, units.count) else { return nil }

            var attributes: [CFString: Any] = [kCTFontAttributeName: font]
            if tracking != 0 {
                attributes[kCTKernAttributeName] = tracking / scale
                attributes[kCTLigatureAttributeName] = 0 // Browsers drop ligatures when text is tracked.
            }
            let string = CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)!
            let line = CTLineCreateWithAttributedString(string)
            bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
                .applying(CGAffineTransform(scaleX: scale, y: scale))
            guard bounds.width > 1, bounds.height > 1, bounds.width.isFinite, bounds.height.isFinite else { return nil }

            runs = (CTLineGetGlyphRuns(line) as! [CTRun]).map { run in
                let count = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(), &glyphs)
                CTRunGetPositions(run, CFRange(), &positions)
                let used = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                return Run(
                    font: CTFontCopyGraphicsFont(used, nil),
                    size: CTFontGetSize(used) * scale,
                    glyphs: glyphs,
                    positions: positions.map { CGPoint(x: $0.x * scale, y: $0.y * scale) }
                )
            }
        }

        private init(runs: [Run], bounds: CGRect) {
            self.runs = runs
            self.bounds = bounds
        }

        /// The same line at another size. Only valid for faces that scale linearly.
        func scaled(by k: Double) -> ShapedLine {
            ShapedLine(
                runs: runs.map { run in
                    Run(font: run.font, size: run.size * k, glyphs: run.glyphs,
                        positions: run.positions.map { CGPoint(x: $0.x * k, y: $0.y * k) })
                },
                bounds: bounds.applying(CGAffineTransform(scaleX: k, y: k))
            )
        }

        func draw(in ctx: CGContext) {
            ctx.textMatrix = .identity
            for run in runs {
                ctx.setFont(run.font)
                ctx.setFontSize(run.size)
                ctx.showGlyphs(run.glyphs, at: run.positions)
            }
        }
    }

    /// Size guesses drawn for every face, and how many faces go on to have all of theirs drawn.
    private static let firstLook = 2
    private static let secondLookFaces = 250
    private static let finalistCount = 60

    /// Best match per family, strongest first.
    func match(_ query: Query, faces: [FontFace]) -> [Match] {
        guard query.text.count >= 2, query.box.width >= 3, query.box.height >= 4 else { return [] }

        let hypotheses = Self.concurrentMap(faces) { self.hypotheses(for: $0, query: query) }.filter { !$0.isEmpty }
        guard !hypotheses.isEmpty, !Task.isCancelled else { return [] }

        let target = Target(query: query)
        let screen = { @Sendable (h: Hypothesis) in
            (h, target.similarity(h.line, offsets: [(0, 0)]) + self.bonus(h, query))
        }
        let firstLook = Self.concurrentMap(hypotheses) { options in
            let scored = options.prefix(Self.firstLook).map(screen)
            return (options: options, scored: scored, best: scored.map(\.1).max() ?? 0)
        }
        // The likeliest sizes show which faces are contenders; only those are worth the rest.
        let contenders = firstLook
            .sorted { $0.best > $1.best }
            .prefix(Self.secondLookFaces)
            .flatMap { $0.options.dropFirst(Self.firstLook) }
        let screened = firstLook.flatMap(\.scored) + Self.concurrentMap(contenders, screen)
        guard !Task.isCancelled else { return [] }

        let finalists = screened.sorted { $0.1 > $1.1 }.prefix(Self.finalistCount).map(\.0)
        let offsets = [-0.5, 0.0, 0.5].flatMap { dy in
            stride(from: -0.75, through: 0.75, by: 0.25).map { (dx: $0, dy: dy) }
        }
        let matches = Self.concurrentMap(Array(finalists)) { h -> Match in
            // Apps choose whether macOS thickens their text ("font smoothing"), so try both.
            let similarity = max(
                target.similarity(h.line, offsets: offsets),
                target.similarity(h.line, offsets: offsets, smoothed: true)
            )
            return Match(
                face: h.face,
                size: h.size,
                trackingEm: h.tracking / h.size,
                similarity: max(0, similarity),
                rank: similarity + self.bonus(h, query)
            )
        }

        var best: [String: Match] = [:]
        for m in matches where m.rank > (best[m.face.family]?.rank ?? -.infinity) { best[m.face.family] = m }
        return best.values.sorted { ($0.rank, $1.face.family) > ($1.rank, $0.face.family) }
    }

    /// Small adjustments that settle near-ties without overturning a clear winner.
    private func bonus(_ h: Hypothesis, _ query: Query) -> Double {
        var value = query.familyBonus[h.face.family] ?? 0
        if h.tracking != 0 { value -= 0.010 }
        if query.knownSize == nil, h.size != h.size.rounded() { value -= 0.008 }
        if let italic = query.knownItalic, italic != h.face.isItalic { value -= 0.15 }
        if h.face.isAppleFont { value += 0.0005 }
        return value
    }

    // MARK: - Size and letter-spacing

    /// Sizes and letter-spacings at which this face could produce ink of the observed extent.
    private func hypotheses(for face: FontFace, query: Query) -> [Hypothesis] {
        let width = Double(query.box.width) / query.scale
        let height = Double(query.box.height) / query.scale
        let gaps = Double(query.text.count - 1)

        let probe = query.knownSize ?? max(8, height / 0.8)
        guard let probed = ShapedLine(query.text, face: face, size: probe, tracking: 0) else { return [] }

        var sizes: [Double]
        if let known = query.knownSize {
            sizes = [known]
        } else {
            let byWidth = (probe * width / probed.bounds.width * 2).rounded() / 2
            let byHeight = probe * height / probed.bounds.height
            let low = (byHeight * 0.94 * 2).rounded(.down) / 2
            sizes = [byWidth] + stride(from: low, through: byHeight * 1.06 + 0.5, by: 0.5).filter { $0 != byWidth }
        }

        var options: [(size: Double, tracking: Double, error: Double, line: ShapedLine)] = []
        for size in sizes where size >= 6 && size <= 400 {
            guard let line = size == probe ? probed
                : face.font.scalesLinearly ? probed.scaled(by: size / probe)
                : ShapedLine(query.text, face: face, size: size, tracking: 0) else { continue }
            let heightError = abs(line.bounds.height - height)
            guard heightError < 1.6 + height * 0.06 else { continue }

            let slack = width - line.bounds.width
            let fraction = size == size.rounded() ? 0 : 0.25
            if abs(slack) < 1.5 {
                options.append((size, 0, heightError + abs(slack) * 0.5 + fraction, line))
            }
            if abs(slack) > 0.5 {
                // Snap to steps designers use; the exact value is below what ink edges can resolve.
                let em = (slack / gaps / size * 200).rounded() / 200
                if em != 0, abs(em) < 0.06 {
                    options.append((size, em * size, heightError + 0.3 + fraction, line))
                }
            }
        }
        options.sort { $0.error < $1.error }
        return options.prefix(query.knownSize == nil ? 5 : 2).compactMap { option in
            // Letter-spaced text needs its own layout, so it waits until the option is kept.
            let line = option.tracking == 0 ? option.line
                : ShapedLine(query.text, face: face, size: option.size, tracking: option.tracking)
            return line.map { Hypothesis(face: face, size: option.size, tracking: option.tracking, line: $0) }
        }
    }

    private static func concurrentMap<T: Sendable, R: Sendable>(_ items: [T], _ transform: @Sendable (T) -> R) -> [R] {
        Array(unsafeUninitializedCapacity: items.count) { buffer, count in
            // Each iteration writes only its own slot, so no lock is needed.
            nonisolated(unsafe) let slots = buffer.baseAddress
            DispatchQueue.concurrentPerform(iterations: items.count) { i in
                (slots! + i).initialize(to: transform(items[i]))
            }
            count = items.count
        }
    }

    // MARK: - Pixel comparison

    /// The observed line, cut out and centred so candidates can be drawn in the same frame.
    private struct Target: Sendable {
        private static let pad = 3
        let width: Int
        let height: Int
        let scale: Double
        let centred: [Float]
        let energy: Float

        init(query: Query) {
            let box = query.box, ink = query.ink
            width = box.width + Self.pad * 2
            height = box.height + Self.pad * 2
            scale = query.scale
            var pixels = [Float](repeating: 0, count: width * height)
            for y in 0..<height {
                let sy = box.y0 - Self.pad + y
                guard sy >= 0, sy < ink.height else { continue }
                for x in 0..<width {
                    let sx = box.x0 - Self.pad + x
                    if sx >= 0, sx < ink.width { pixels[y * width + x] = ink.values[sy * ink.width + sx] }
                }
            }
            centred = vDSP.add(-vDSP.mean(pixels), pixels)
            energy = vDSP.sumOfSquares(centred)
        }

        /// Best normalized correlation over the given sub-pixel offsets.
        func similarity(_ line: ShapedLine, offsets: [(dx: Double, dy: Double)], smoothed: Bool = false) -> Double {
            var best = -1.0
            var bytes = [UInt8](repeating: 0, count: width * height)
            var pixels = [Float](repeating: 0, count: width * height)
            for offset in offsets {
                let drawn = bytes.withUnsafeMutableBytes { raw -> Bool in
                    memset(raw.baseAddress!, 0, raw.count)
                    guard let ctx = CGContext(
                        data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                        bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0
                    ) else { return false }
                    ctx.setShouldAntialias(true)
                    ctx.setAllowsFontSmoothing(smoothed)
                    ctx.setShouldSmoothFonts(smoothed)
                    ctx.setAllowsFontSubpixelPositioning(true)
                    ctx.setShouldSubpixelPositionFonts(true)
                    ctx.setAllowsFontSubpixelQuantization(false)
                    ctx.setShouldSubpixelQuantizeFonts(false)
                    ctx.translateBy(
                        x: Double(width) / 2 - line.bounds.midX * scale + offset.dx,
                        y: Double(height) / 2 - line.bounds.midY * scale + offset.dy
                    )
                    ctx.scaleBy(x: scale, y: scale)
                    ctx.setFillColor(gray: 1, alpha: 1)
                    line.draw(in: ctx)
                    return true
                }
                guard drawn else { continue }
                vDSP_vfltu8(bytes, 1, &pixels, 1, vDSP_Length(pixels.count))
                let candidate = vDSP.add(-vDSP.mean(pixels), pixels)
                let norm = (vDSP.sumOfSquares(candidate) * energy).squareRoot()
                if norm > 0 { best = max(best, Double(vDSP.dot(candidate, centred) / norm)) }
            }
            return best
        }
    }
}
