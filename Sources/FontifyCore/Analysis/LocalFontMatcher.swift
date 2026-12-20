import Foundation
import CoreGraphics
import AppKit
import Vision

/// Offline typography analyzer: finds the main line of text in an image, then identifies its font,
/// size, weight and letter-spacing by redrawing that line in the installed fonts (`TextLineMatcher`).
public final class LocalFontMatcher: @unchecked Sendable {
    public let catalog: FontCatalog
    private let lineMatcher = TextLineMatcher()

    /// Below this the best candidate is likely only the nearest lookalike, so no family is named.
    /// On browser-drawn samples this keeps about 99% of correct answers. It rejects only about half
    /// of the wrong ones given for fonts that are not installed, since close lookalikes score as high.
    static let minimumFamilySimilarity = 0.93

    public init(catalog: FontCatalog = .shared) {
        self.catalog = catalog
    }

    /// Analyzes typography inside a cropped pixel region.
    ///
    /// - Parameters:
    ///   - knownText: Text the app reports for this element. Used to correct OCR.
    ///   - knownSizePt: Size the app reports. Chromium's ignores page zoom, so it is checked
    ///     against the pixels rather than trusted.
    ///   - knownItalic: Slant the app reports.
    ///   - fastMode: Live hover. Uses quick OCR when its reading agrees with `knownText`.
    public func analyzeTypography(
        cgImage: CGImage,
        knownText: String? = nil,
        knownSizePt: Double? = nil,
        knownItalic: Bool? = nil,
        scaleFactor: Double = 2.0,
        runFontMatching: Bool = true,
        preferredAppFonts: [String: Double] = [:],
        appBundleProfile: AppBundleFontProfile? = nil,
        strictAppFonts: Bool = true,
        fastMode: Bool = false
    ) -> TypographyInfo? {
        guard let buffer = PixelBuffer(cgImage: cgImage),
              buffer.width >= 6, buffer.height >= 6,
              let ink = InkMask(buffer: buffer),
              let inkBox = ink.boundingBox(), inkBox.height >= 4, inkBox.width >= 3 else {
            return nil
        }
        let scale = max(scaleFactor, 1.0)
        let known = cleanedText(knownText)
        let reading = findLine(in: cgImage, ink: ink, inkBox: inkBox, knownText: known, fastMode: fastMode)
        var text = reading?.spellings.first ?? known
        let box = reading?.box ?? inkBox

        var matches: [TextLineMatcher.Match] = []
        var sizeConfirmed = false
        if runFontMatching, let reading, !Task.isCancelled {
            var query = TextLineMatcher.Query(
                ink: ink, box: box, text: reading.spellings[0], scale: scale,
                knownSize: knownSizePt, knownItalic: knownItalic,
                familyBonus: familyBonus(preferredAppFonts, profile: appBundleProfile, strict: strictAppFonts)
            )
            let faces = FontFaceCatalog.shared.faces(for: catalog.candidateFamilies())
            for spelling in reading.spellings {
                query.text = spelling
                let found = lineMatcher.match(query, faces: faces)
                if (found.first?.similarity ?? 0) > (matches.first?.similarity ?? 0) {
                    matches = found
                    text = spelling
                }
                if (matches.first?.similarity ?? 0) >= Self.minimumFamilySimilarity || Task.isCancelled { break }
            }
            query.text = text ?? reading.spellings[0]
            sizeConfirmed = knownSizePt != nil
            // A poor fit at the reported size means the page is zoomed or the size belongs to
            // different text, so solve for the size from the pixels instead.
            if knownSizePt != nil, (matches.first?.similarity ?? 0) < Self.minimumFamilySimilarity, !Task.isCancelled {
                query.knownSize = nil
                let free = lineMatcher.match(query, faces: faces)
                if (free.first?.similarity ?? 0) > (matches.first?.similarity ?? 0) + 0.03 {
                    matches = free
                    sizeConfirmed = false
                }
            }
        }

        let best = matches.first
        let isConfident = (best?.similarity ?? 0) >= Self.minimumFamilySimilarity
        let size = sizeConfirmed ? knownSizePt! : (best?.size ?? estimateFontSizePt(
            inkHeightPx: Double(box.height), text: text, scaleFactor: scale
        ))

        return TypographyInfo(
            textSample: text,
            fontFamily: isConfident ? best?.face.family : nil,
            postScriptName: isConfident ? best?.face.postScriptName : nil,
            sizePt: sizeConfirmed ? size : max(6.0, (size * 2.0).rounded() / 2.0),
            weight: best?.face.weight ?? weightHint(ink: ink, box: box, text: text),
            lineHeightPt: reading?.lineSpacingPx.map { ($0 / scale).rounded() },
            isItalic: knownItalic ?? best?.face.isItalic ?? false,
            isMonospace: best?.face.isMonospace ?? false,
            confidence: .estimated(best?.similarity ?? 0.5),
            topMatches: matches.prefix(3).map { candidate($0, profile: appBundleProfile) },
            appBundledFamilies: appBundleProfile?.bundledFamilies ?? [],
            letterSpacingEm: best?.trackingEm,
            sizeIsExact: sizeConfirmed
        )
    }

    private func candidate(_ match: TextLineMatcher.Match, profile: AppBundleFontProfile?) -> FontMatchCandidate {
        let family = match.face.family
        return FontMatchCandidate(
            familyName: family,
            postScriptName: match.face.postScriptName,
            similarity: match.similarity,
            bundledInApp: profile?.bundledFamilies.contains(family) == true ? profile?.appName : nil,
            fontFileName: profile?.familyToFileName[family]
        )
    }

    /// Fonts the app ships are the likeliest answer between near-identical candidates.
    private func familyBonus(
        _ preferred: [String: Double], profile: AppBundleFontProfile?, strict: Bool
    ) -> [String: Double] {
        var bonus = preferred.mapValues { min(0.018, $0) }
        guard let profile else { return bonus }
        for family in profile.declaredCSSFamilies { bonus[family, default: 0] += strict ? 0.012 : 0.004 }
        for family in profile.bundledFamilies { bonus[family, default: 0] += strict ? 0.030 : 0.010 }
        return bonus
    }

    // MARK: - Finding the text line

    struct LineReading {
        /// What the line may say, likeliest first. Never empty.
        let spellings: [String]
        let box: InkMask.Box
        let lineSpacingPx: Double?
    }

    private struct OCRLine {
        let text: String
        let rect: CGRect
        let confidence: Double
    }

    /// Picks the line to match and settles what it says. Accessibility text is exact but may cover
    /// more than is visible (wrapped or truncated text, a spoken label), while OCR sees only what is
    /// drawn but misreads characters. So OCR locates the line and known text corrects its spelling.
    private func findLine(
        in image: CGImage, ink: InkMask, inkBox: InkMask.Box, knownText: String?, fastMode: Bool
    ) -> LineReading? {
        var lines = fastMode ? recognizeLines(in: image, level: .fast) : recognizeLines(in: image, level: .accurate)
        func aligned(_ lines: [OCRLine]) -> [Located?] {
            lines.map { line in knownText.flatMap { Self.locate(line.text, in: $0) } }
        }
        var spellings = aligned(lines)
        // Quick OCR is only good enough when the app's own text vouches for it.
        if fastMode, !spellings.contains(where: { $0 != nil }) {
            lines = recognizeLines(in: image, level: .accurate)
            spellings = aligned(lines)
        }

        let readings = zip(lines, spellings).map { (line: $0, known: $1) }
        func score(_ r: (line: OCRLine, known: Located?)) -> Double {
            let letters = Double(min((r.known?.text ?? r.line.text).filter { $0.isLetter || $0.isNumber }.count, 40))
            return letters * r.line.rect.height.squareRoot() * (r.known != nil ? 2 : r.line.confidence)
        }
        for (line, known) in readings.sorted(by: { score($0) > score($1) }) {
            guard known != nil || line.confidence >= 0.45 else { continue }
            if let box = ink.lineBox(near: line.rect) {
                let options = known.map { Self.spellings($0, readAs: line.text) } ?? [line.text]
                return LineReading(spellings: options, box: box, lineSpacingPx: Self.lineSpacing(lines))
            }
        }

        // OCR often misses very short labels. If the ink is a single line, the app's text is enough.
        if lines.isEmpty, let knownText, knownText.count <= 40, !knownText.contains("\n"),
           Double(inkBox.width) > Double(inkBox.height) * 0.3 * Double(knownText.count),
           Double(inkBox.width) < Double(inkBox.height) * 1.6 * Double(knownText.count) {
            return LineReading(spellings: [knownText], box: inkBox, lineSpacingPx: nil)
        }
        return nil
    }

    private func recognizeLines(in image: CGImage, level: VNRequestTextRecognitionLevel) -> [OCRLine] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = false
        guard (try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])) != nil else { return [] }
        let w = Double(image.width), h = Double(image.height)
        return (request.results ?? []).compactMap { observation in
            guard let top = observation.topCandidates(1).first,
                  let text = cleanedText(Self.joinEllipsis(top.string)) else { return nil }
            let b = observation.boundingBox
            return OCRLine(
                text: text,
                rect: CGRect(x: b.minX * w, y: (1 - b.maxY) * h, width: b.width * w, height: b.height * h),
                confidence: Double(top.confidence)
            )
        }
    }

    private static func lineSpacing(_ lines: [OCRLine]) -> Double? {
        let sorted = lines.sorted { $0.rect.midY < $1.rect.midY }
        let gaps = zip(sorted.dropFirst(), sorted).compactMap { next, previous -> Double? in
            let gap = next.rect.midY - previous.rect.midY
            return gap > previous.rect.height * 0.7 && gap < previous.rect.height * 2.6 ? gap : nil
        }.sorted()
        return gaps.isEmpty ? nil : gaps[gaps.count / 2]
    }

    /// OCR reads a trailing ellipsis as loose dots ("notes .."), but it is drawn as one character.
    static func joinEllipsis(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s*\.{2,}\s*$"#, with: "…", options: .regularExpression)
    }

    struct Located: Equatable {
        let text: String
        /// What comes next in the source. Not empty when the line was wrapped or cut off.
        let following: String
    }

    /// A label cut off by its container is drawn with an ellipsis the app's text does not contain,
    /// and OCR is often one letter out about where the cut falls.
    static func spellings(_ known: Located, readAs ocr: String) -> [String] {
        guard let next = known.following.first else { return [known.text] }
        let cut = [known.text, known.text + String(next), String(known.text.dropLast())]
            .map { $0.trimmingCharacters(in: .whitespaces) + "…" }
        let sawEllipsis = ocr.hasSuffix(".") || ocr.hasSuffix("…") || ocr.hasSuffix("•")
        return sawEllipsis ? cut + [known.text] : [known.text] + cut
    }

    /// Finds the part of `source` that `reading` is an imperfect reading of, or `nil` if they
    /// disagree by more than OCR noise would explain. Approximate substring search by edit distance.
    static func locate(_ reading: String, in source: String) -> Located? {
        // Browsers collapse whitespace when drawing.
        let text = Array(source.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(4000))
        let pattern = Array(reading)
        guard !text.isEmpty, pattern.count >= 2 else { return nil }

        func fold(_ c: Character) -> Character { c.lowercased().first ?? c }
        let t = text.map(fold), p = pattern.map(fold)
        // row[j]: cost of matching the pattern so far against text ending at j; start[j]: where it began.
        var row = [Int](repeating: 0, count: t.count + 1)
        var start = Array(0...t.count)
        for i in 1...p.count {
            var nextRow = row, nextStart = start
            nextRow[0] = i
            nextStart[0] = 0
            for j in stride(from: 1, through: t.count, by: 1) {
                let swap = row[j - 1] + (p[i - 1] == t[j - 1] ? 0 : 1)
                let extra = row[j] + 1, missing = nextRow[j - 1] + 1
                if swap <= extra, swap <= missing {
                    nextRow[j] = swap; nextStart[j] = start[j - 1]
                } else if extra <= missing {
                    nextRow[j] = extra; nextStart[j] = start[j]
                } else {
                    nextRow[j] = missing; nextStart[j] = nextStart[j - 1]
                }
            }
            row = nextRow
            start = nextStart
        }
        guard let end = row.indices.min(by: { row[$0] < row[$1] }), row[end] <= p.count / 4, end > start[end] else { return nil }
        var from = start[end], to = end
        while from < to, text[from] == " " { from += 1 }
        while to > from, text[to - 1] == " " { to -= 1 }
        guard to - from >= 2 else { return nil }
        return Located(text: String(text[from..<to]), following: String(text[to...].prefix(8)))
    }

    // MARK: - Rough estimates without matching

    private func estimateNormalizedCapHeightPx(inkHeightPx: Double, text: String?) -> Double {
        guard let text, !text.isEmpty else {
            return inkHeightPx * 0.82
        }
        let hasCapsOrAscenders = text.contains { ch in
            ch.isUppercase || ch.isNumber || "bdfhklt".contains(ch)
        }
        let hasDescenders = text.contains { ch in
            "gjpqy".contains(ch)
        }
        if hasCapsOrAscenders && hasDescenders {
            return inkHeightPx * (0.72 / 0.96)
        } else if hasCapsOrAscenders {
            return inkHeightPx
        } else if hasDescenders {
            return inkHeightPx * (0.72 / 0.76)
        } else {
            return inkHeightPx * (0.72 / 0.52)
        }
    }

    /// Rough size from ink height alone, for when matching is skipped or finds nothing.
    private func estimateFontSizePt(inkHeightPx: Double, text: String?, scaleFactor: Double) -> Double {
        let capHeightPx = estimateNormalizedCapHeightPx(inkHeightPx: inkHeightPx, text: text)
        return max(6.0, (capHeightPx / 0.715) / max(scaleFactor, 1.0))
    }

    private func weightHint(ink: InkMask, box: InkMask.Box, text: String?) -> FontWeightClass {
        let stroke = estimateMedianStrokeWidth(mask: ink.values, width: ink.width, height: ink.height, box: box)
        let cap = estimateNormalizedCapHeightPx(inkHeightPx: Double(box.height), text: text)
        return FontWeightClass.fromStrokeRatio(stroke / max(cap, 4.0))
    }

    private func estimateMedianStrokeWidth(
        mask: [Float],
        width: Int,
        height: Int,
        box: InkMask.Box
    ) -> Double {
        var runs: [Int] = []
        runs.reserveCapacity(256)
        let thresh: Float = 0.45

        let yEnd = min(height, box.y1)
        let xEnd = min(width, box.x1)
        guard box.y0 < yEnd, box.x0 < xEnd else {
            return max(1.0, Double(box.height) * 0.13)
        }

        for y in box.y0..<yEnd {
            var run = 0
            for x in box.x0..<xEnd {
                if mask[y * width + x] >= thresh {
                    run += 1
                } else if run > 0 {
                    if run <= box.height / 2 {
                        runs.append(run)
                    }
                    run = 0
                }
            }
            if run > 0 && run <= box.height / 2 {
                runs.append(run)
            }
        }

        guard !runs.isEmpty else { return max(1.0, Double(box.height) * 0.13) }
        runs.sort()
        return Double(runs[Int(Double(runs.count) * 0.40)])
    }

    private func cleanedText(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
