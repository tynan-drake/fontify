import Foundation
import CoreGraphics
import Vision

public struct ScreenshotDocument: Sendable {
    public let id: UUID
    public let name: String
    public let image: CGImage
    public let scaleFactor: Double
    public let elements: [InspectedElement]
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        image: CGImage,
        scaleFactor: Double,
        elements: [InspectedElement],
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.image = image
        self.scaleFactor = scaleFactor
        self.elements = elements
        self.createdAt = createdAt
    }

    public var sizePt: CGSize {
        CGSize(
            width: Double(image.width) / scaleFactor,
            height: Double(image.height) / scaleFactor
        )
    }

    public var sizePx: CGSize {
        CGSize(width: image.width, height: image.height)
    }
}

/// 100% local screenshot analyzer that detects text blocks, rectangular UI cards/controls,
/// computes colors/contrast/borders/radii, builds spacing guides, and runs CoreText font matching.
public final class ScreenshotAnalyzer: @unchecked Sendable {
    private let surfaceAnalyzer: SurfaceAnalyzer
    private let fontMatcher: LocalFontMatcher

    public init(
        surfaceAnalyzer: SurfaceAnalyzer = SurfaceAnalyzer(),
        fontMatcher: LocalFontMatcher = LocalFontMatcher()
    ) {
        self.surfaceAnalyzer = surfaceAnalyzer
        self.fontMatcher = fontMatcher
    }

    /// Auto-guesses display scale factor (`1x`, `2x`, `3x`) from image pixel dimensions.
    /// Recognizes common iPhone / Android `@3x` portrait resolutions and Retina macOS `@2x`.
    public static func guessScaleFactor(for image: CGImage) -> Double {
        let w = image.width
        let h = image.height
        let minDim = min(w, h)
        let maxDim = max(w, h)

        // Typical modern iPhone/Android @3x screenshots: ~1080-1440px wide, ~2200-3120px tall
        let aspect = Double(maxDim) / Double(max(minDim, 1))
        if aspect >= 1.75 && minDim >= 1080 && minDim <= 1450 {
            return 3.0
        }
        // Standard Retina macOS / iPad screenshots
        if maxDim >= 1000 {
            return 2.0
        }
        return 1.0
    }

    /// Runs full local segmentation on a screenshot image (text + UI rectangles + surface analysis + spacing).
    public func analyzeScreenshot(
        image: CGImage,
        name: String = "Screenshot",
        scaleFactor: Double? = nil
    ) async -> ScreenshotDocument {
        let scale = scaleFactor ?? Self.guessScaleFactor(for: image)
        guard let fullBuffer = PixelBuffer(cgImage: image) else {
            return ScreenshotDocument(name: name, image: image, scaleFactor: scale, elements: [])
        }

        let imgW = Double(image.width)
        let imgH = Double(image.height)

        // 1. Run Vision text detection & rectangle detection
        let textObservations = detectTextRegions(in: image)
        let rectObservations = detectUIRectangles(in: image)

        var rawElements: [InspectedElement] = []

        // 2. Process detected UI rectangles (cards, buttons, inputs, containers)
        for (idx, rectPx) in rectObservations.enumerated() {
            let clamped = rectPx.intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
            guard clamped.width >= 16, clamped.height >= 12 else { continue }

            // Skip nearly full-image bounding boxes
            if clamped.width > imgW * 0.96 && clamped.height > imgH * 0.96 { continue }

            let marginPx = Int(round(4.0 * scale))
            let paddedPx = clamped.insetBy(dx: -CGFloat(marginPx), dy: -CGFloat(marginPx))
                .intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
            let actualMargin = Int(min(
                clamped.minX - paddedPx.minX,
                clamped.minY - paddedPx.minY,
                paddedPx.maxX - clamped.maxX,
                paddedPx.maxY - clamped.maxY
            ))

            let surface = fullBuffer.cropped(to: paddedPx).map {
                surfaceAnalyzer.analyze(buffer: $0, outerMarginPx: max(0, actualMargin), scaleFactor: scale)
            }

            let framePt = CGRect(
                x: clamped.minX / scale,
                y: clamped.minY / scale,
                width: clamped.width / scale,
                height: clamped.height / scale
            )

            let roleDesc = classifyBoxRole(framePt: framePt, surface: surface)
            rawElements.append(InspectedElement(
                id: "rect-\(idx)-\(Int(framePt.minX))-\(Int(framePt.minY))",
                frame: framePt,
                scaleFactor: scale,
                role: "UISurface",
                roleDescription: roleDesc,
                source: .screenshotVision,
                surface: surface,
                hierarchyDepth: 0
            ))
        }

        // 3. Process detected text lines (fast initial metrics; deep font matching runs on selection or top items)
        for (idx, item) in textObservations.enumerated() {
            let clamped = item.pixelRect.intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
            guard clamped.width >= 6, clamped.height >= 6 else { continue }

            let surface = fullBuffer.cropped(to: clamped).map {
                surfaceAnalyzer.analyze(buffer: $0, outerMarginPx: 0, scaleFactor: scale)
            }

            // Fast typography measurement (size + stroke weight; defer full 30-font CoreText match until selection for snappy load)
            let typo: TypographyInfo?
            if let croppedCG = image.cropping(to: clamped) {
                typo = fontMatcher.analyzeTypography(
                    cgImage: croppedCG,
                    knownText: item.text,
                    scaleFactor: scale,
                    runFontMatching: false
                )
            } else {
                typo = nil
            }

            let framePt = CGRect(
                x: clamped.minX / scale,
                y: clamped.minY / scale,
                width: clamped.width / scale,
                height: clamped.height / scale
            )

            rawElements.append(InspectedElement(
                id: "text-\(idx)-\(Int(framePt.minX))-\(Int(framePt.minY))",
                frame: framePt,
                scaleFactor: scale,
                role: "Text",
                roleDescription: "Text",
                title: nil,
                textValue: item.text,
                source: .screenshotVision,
                typography: typo,
                surface: surface,
                hierarchyDepth: 1
            ))
        }

        // 4. Deduplicate overlapping boxes & attach parent/sibling spacing guides
        let deduplicated = deduplicateElements(rawElements)
        let withSpacing = attachSpacingGuides(to: deduplicated, imageSizePt: CGSize(width: imgW / scale, height: imgH / scale))

        return ScreenshotDocument(
            name: name,
            image: image,
            scaleFactor: scale,
            elements: withSpacing
        )
    }

    /// Runs full offline CoreText font matching for a specific element (or custom marquee selection) in a screenshot.
    public func runDeepFontMatch(
        for element: InspectedElement,
        in image: CGImage,
        scaleFactor: Double,
        appBundleProfile: AppBundleFontProfile? = nil,
        strictAppFonts: Bool = true
    ) -> InspectedElement {
        let pxRect = CGRect(
            x: element.frame.minX * scaleFactor,
            y: element.frame.minY * scaleFactor,
            width: element.frame.width * scaleFactor,
            height: element.frame.height * scaleFactor
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

        guard pxRect.width >= 4, pxRect.height >= 4,
              let croppedCG = image.cropping(to: pxRect) else {
            return element
        }

        let typography = fontMatcher.analyzeTypography(
            cgImage: croppedCG,
            knownText: element.textValue ?? element.title,
            scaleFactor: scaleFactor,
            runFontMatching: true,
            appBundleProfile: appBundleProfile,
            strictAppFonts: strictAppFonts
        )

        let mergedTypography: TypographyInfo? = typography ?? element.typography
        return element.withUpdated(typography: .some(mergedTypography))
    }

    /// Analyzes an arbitrary user-drawn marquee box on the screenshot.
    public func analyzeCustomSelection(
        rectPt: CGRect,
        in image: CGImage,
        scaleFactor: Double,
        appBundleProfile: AppBundleFontProfile? = nil,
        strictAppFonts: Bool = true
    ) -> InspectedElement? {
        let pxRect = CGRect(
            x: rectPt.minX * scaleFactor,
            y: rectPt.minY * scaleFactor,
            width: rectPt.width * scaleFactor,
            height: rectPt.height * scaleFactor
        ).intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

        guard pxRect.width >= 4, pxRect.height >= 4 else { return nil }

        let marginPx = Int(round(4.0 * scaleFactor))
        let paddedPx = pxRect.insetBy(dx: -CGFloat(marginPx), dy: -CGFloat(marginPx))
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))

        let actualMargin = Int(min(
            pxRect.minX - paddedPx.minX,
            pxRect.minY - paddedPx.minY,
            paddedPx.maxX - pxRect.maxX,
            paddedPx.maxY - pxRect.maxY
        ))

        let surface: SurfaceColorInfo?
        if let paddedImg = image.cropping(to: paddedPx), let buf = PixelBuffer(cgImage: paddedImg) {
            surface = surfaceAnalyzer.analyze(buffer: buf, outerMarginPx: max(0, actualMargin), scaleFactor: scaleFactor)
        } else {
            surface = nil
        }

        let typography: TypographyInfo?
        if let croppedCG = image.cropping(to: pxRect) {
            typography = fontMatcher.analyzeTypography(
                cgImage: croppedCG,
                knownText: nil,
                scaleFactor: scaleFactor,
                runFontMatching: true,
                appBundleProfile: appBundleProfile,
                strictAppFonts: strictAppFonts
            )
        } else {
            typography = nil
        }

        return InspectedElement(
            id: "manual-\(UUID().uuidString)",
            frame: rectPt,
            scaleFactor: scaleFactor,
            role: "Selection",
            roleDescription: "Custom Region",
            textValue: typography?.textSample,
            source: .manualSelection,
            typography: typography,
            surface: surface
        )
    }

    // MARK: - Vision Detection

    private struct DetectedText {
        let text: String
        let pixelRect: CGRect
    }

    private func detectTextRegions(in image: CGImage) -> [DetectedText] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results else { return [] }
        let imgW = Double(image.width)
        let imgH = Double(image.height)

        return observations.compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            let str = top.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !str.isEmpty else { return nil }
            let bb = obs.boundingBox
            let rect = CGRect(
                x: bb.minX * imgW,
                y: (1.0 - bb.maxY) * imgH,
                width: bb.width * imgW,
                height: bb.height * imgH
            ).insetBy(dx: -2, dy: -2)
            return DetectedText(text: str, pixelRect: rect)
        }
    }

    private func detectUIRectangles(in image: CGImage) -> [CGRect] {
        let request = VNDetectRectanglesRequest()
        request.maximumObservations = 60
        request.minimumConfidence = 0.45
        request.minimumSize = 0.02
        request.minimumAspectRatio = 0.08
        request.maximumAspectRatio = 1.0
        request.quadratureTolerance = 12.0

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return []
        }

        guard let observations = request.results else { return [] }
        let imgW = Double(image.width)
        let imgH = Double(image.height)

        return observations.map { obs in
            let bb = obs.boundingBox
            return CGRect(
                x: bb.minX * imgW,
                y: (1.0 - bb.maxY) * imgH,
                width: bb.width * imgW,
                height: bb.height * imgH
            )
        }
    }

    // MARK: - Helpers

    private func classifyBoxRole(framePt: CGRect, surface: SurfaceColorInfo?) -> String {
        let w = framePt.width
        let h = framePt.height
        if h >= 22 && h <= 56 && w >= 44 && w <= 360 {
            if let r = surface?.cornerRadiusPt, r >= h * 0.4 {
                return "Pill / Button"
            }
            return "Control / Button"
        }
        if w >= 120 && h >= 80 {
            return "Card / Container"
        }
        if abs(w - h) <= 6 && w <= 64 {
            return "Icon / Avatar"
        }
        return "UI Block"
    }

    private func deduplicateElements(_ elements: [InspectedElement]) -> [InspectedElement] {
        var kept: [InspectedElement] = []
        for elem in elements {
            let isDup = kept.contains { existing in
                guard existing.role == elem.role else { return false }
                let inter = existing.frame.intersection(elem.frame)
                guard !inter.isNull else { return false }
                let interArea = inter.width * inter.height
                let unionArea = existing.frame.width * existing.frame.height + elem.frame.width * elem.frame.height - interArea
                return unionArea > 0 && (interArea / unionArea) > 0.82
            }
            if !isDup {
                kept.append(elem)
            }
        }
        // Order smallest/deepest elements first for intuitive hit-testing
        return kept.sorted {
            ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height)
        }
    }

    private func attachSpacingGuides(to elements: [InspectedElement], imageSizePt: CGSize) -> [InspectedElement] {
        let canvasRect = CGRect(origin: .zero, size: imageSizePt)
        return elements.map { elem in
            // Find tightest enclosing element (or canvas)
            let enclosing = elements
                .filter { candidate in
                    candidate.id != elem.id &&
                    candidate.frame.contains(elem.frame.insetBy(dx: 1, dy: 1)) &&
                    (candidate.frame.width * candidate.frame.height) > (elem.frame.width * elem.frame.height * 1.15)
                }
                .min { ($0.frame.width * $0.frame.height) < ($1.frame.width * $1.frame.height) }

            let parentFrame = enclosing?.frame ?? canvasRect
            let insets = EdgeInsetsPt(
                top: max(0, elem.frame.minY - parentFrame.minY),
                right: max(0, parentFrame.maxX - elem.frame.maxX),
                bottom: max(0, parentFrame.maxY - elem.frame.maxY),
                left: max(0, elem.frame.minX - parentFrame.minX)
            )
            let guides = SpacingInfo.guidesBetween(source: elem.frame, target: parentFrame)
            return elem.withUpdated(spacing: SpacingInfo(parentFrame: parentFrame, parentInsets: insets, guides: guides))
        }
    }
}
