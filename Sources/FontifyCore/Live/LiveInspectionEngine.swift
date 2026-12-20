import Foundation
import CoreGraphics
import AppKit
import os

/// Combines fast Accessibility tree lookup with asynchronous ScreenCaptureKit pixel enrichment
/// (colors, contrast, border, corner radius, and local font matching with per-app consensus tie-breaking).
public final class LiveInspectionEngine: @unchecked Sendable {
    public let axInspector: AccessibilityInspector
    public let screenSampler: LiveScreenSampler
    public let surfaceAnalyzer: SurfaceAnalyzer
    public let fontMatcher: LocalFontMatcher

    /// Tracks high-confidence / exact font families observed per app so short ambiguous labels
    /// in the same app stay consistent instead of flipping between near-identical fonts.
    private let appFontConsensus = OSAllocatedUnfairLock<[String: [String: Double]]>(initialState: [:])

    public init(
        axInspector: AccessibilityInspector = AccessibilityInspector(),
        screenSampler: LiveScreenSampler = LiveScreenSampler(),
        surfaceAnalyzer: SurfaceAnalyzer = SurfaceAnalyzer(),
        fontMatcher: LocalFontMatcher = LocalFontMatcher()
    ) {
        self.axInspector = axInspector
        self.screenSampler = screenSampler
        self.surfaceAnalyzer = surfaceAnalyzer
        self.fontMatcher = fontMatcher
    }

    /// Synchronous, 60fps-capable Accessibility lookup for immediate hover bounding box & redlines.
    public func quickInspect(
        atAXPoint point: CGPoint,
        parentOffset: Int = 0,
        siblingOffset: Int = 0,
        scaleFactor: Double = 2.0
    ) -> InspectedElement? {
        let elem = axInspector.inspectElement(
            atAXPoint: point,
            parentOffset: parentOffset,
            siblingOffset: siblingOffset,
            scaleFactor: scaleFactor
        )
        // Record exact AX font into per-app consensus immediately
        if let elem, let app = elem.appName, let family = elem.typography?.fontFamily, elem.typography?.confidence.isExact == true {
            recordAppFontObservation(appName: app, family: family, weight: 0.025)
        }
        return elem
    }

    /// Enriches a quick-inspected element in two streaming phases:
    /// - Phase 1 (~15ms): ScreenCaptureKit crop + SurfaceAnalyzer (colors, contrast, border, corner radius) -> fires `onSurfaceReady` immediately!
    /// - Phase 2 (~40–90ms): Local typography & font matching (with fastMode for live hover).
    public func enrichWithPixels(
        element: InspectedElement,
        runDeepFontMatch: Bool = true,
        strictAppFonts: Bool = true,
        fastMode: Bool = true,
        useElectronInspector: Bool = false,
        cursorAXPoint: CGPoint? = nil,
        onSurfaceReady: (@Sendable (InspectedElement) -> Void)? = nil
    ) async -> InspectedElement {
        guard element.frame.width >= 4, element.frame.height >= 4,
              element.frame.width <= 2400, element.frame.height <= 1600 else {
            return element
        }

        guard let region = try? await screenSampler.captureRegion(axRect: element.frame, outerMarginPt: 4.0) else {
            return element
        }

        guard let buffer = PixelBuffer(cgImage: region.image) else {
            return element
        }

        let pixelSurface = surfaceAnalyzer.analyze(
            buffer: buffer,
            outerMarginPx: region.outerMarginPx,
            scaleFactor: region.scaleFactor
        )

        let mergedSurface: SurfaceColorInfo
        if let axSurface = element.surface {
            mergedSurface = SurfaceColorInfo(
                background: axSurface.background ?? pixelSurface.background,
                foreground: axSurface.foreground ?? pixelSurface.foreground,
                border: pixelSurface.border,
                cornerRadiusPt: pixelSurface.cornerRadiusPt,
                cornerRadiusConfidence: pixelSurface.cornerRadiusConfidence
            )
        } else {
            mergedSurface = pixelSurface
        }

        // Phase 1: Immediately deliver colors, contrast, border, and corner radius to the HUD!
        let surfaceEnriched = element.withUpdated(
            surface: .some(mergedSurface),
            source: .accessibilityWithPixels
        )
        onSurfaceReady?(surfaceEnriched)

        var mergedTypography = element.typography
        let shouldAnalyzeTypography = (mergedTypography == nil || mergedTypography?.fontFamily == nil) &&
            isLikelyTextBearing(element: element)

        if shouldAnalyzeTypography {
            guard !Task.isCancelled else { return surfaceEnriched }

            // Keep the small 4pt outer margin on `region.image` so tight leaf AXStaticText glyphs
            // don't touch the image border (Vision OCR is much more reliable with a small quiet margin).
            let targetImg = region.image

            let bundleURL = element.processID.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleURL }

            // Ask the app's own browser engine first, if the user allows it: that answer is exact.
            if useElectronInspector, let pid = element.processID, let bundleURL {
                // The cursor is only over this element while the deepest layer is selected.
                let center = CGPoint(x: element.frame.midX, y: element.frame.midY)
                let point = cursorAXPoint.flatMap { element.frame.contains($0) ? $0 : nil } ?? center
                if let exact = await ElectronFontInspector.shared.typography(
                    pid: pid, bundleURL: bundleURL, at: point,
                    expectedText: element.textValue ?? element.title
                ) {
                    if let app = element.appName, let family = exact.fontFamily {
                        recordAppFontObservation(appName: app, family: family, weight: 0.025)
                    }
                    return surfaceEnriched.withUpdated(typography: .some(exact))
                }
                guard !Task.isCancelled else { return surfaceEnriched }
            }

            // Inspect the hovered app's `.app` bundle for its bundled fonts & CSS @font-face declarations
            let appProfile = bundleURL.map { fontMatcher.catalog.registerFontsForApp(bundleURL: $0) }

            let priors = priorsForApp(element.appName, role: element.role)
            if let est = fontMatcher.analyzeTypography(
                cgImage: targetImg,
                knownText: element.textValue ?? element.title,
                knownSizePt: element.typography?.sizePt,
                // An unset flag is also what an app that says nothing about slant looks like.
                knownItalic: element.typography?.isItalic == true ? true : nil,
                scaleFactor: region.scaleFactor,
                runFontMatching: runDeepFontMatch,
                preferredAppFonts: priors,
                appBundleProfile: appProfile,
                strictAppFonts: strictAppFonts,
                fastMode: fastMode
            ) {
                mergedTypography = est
                // If this was a strong, longer text sample (>= 6 chars), reinforce app consensus
                if let app = element.appName,
                   let family = est.fontFamily,
                   let sample = est.textSample, sample.count >= 6,
                   case .estimated(let sim) = est.confidence, sim >= 0.93 {
                    recordAppFontObservation(appName: app, family: family, weight: 0.014)
                }
            }
        }

        return surfaceEnriched.withUpdated(
            typography: .some(mergedTypography)
        )
    }

    private func priorsForApp(_ appName: String?, role: String) -> [String: Double] {
        // Zero hardcoded SF Pro bias — only use fonts actually observed in this specific app!
        guard let appName else { return [:] }
        return appFontConsensus.withLock { $0[appName] ?? [:] }
    }

    private func recordAppFontObservation(appName: String, family: String, weight: Double) {
        appFontConsensus.withLock { map in
            var appMap = map[appName] ?? [:]
            appMap[family] = min(0.026, max(appMap[family] ?? 0, weight))
            map[appName] = appMap
        }
    }

    private func isLikelyTextBearing(element: InspectedElement) -> Bool {
        if let t = element.textValue, !t.isEmpty { return true }
        if let title = element.title, !title.isEmpty { return true }
        let textRoles: Set<String> = [
            "AXStaticText", "AXButton", "AXTextField", "AXTextArea",
            "AXHeading", "AXLink", "AXMenuItem", "AXCheckBox",
            "AXRadioButton", "AXPopUpButton", "AXCell", "AXRow",
            "AXGroup", "AXGenericElement"
        ]
        if textRoles.contains(element.role) && element.frame.height <= 320 && element.frame.width <= 1400 {
            return true
        }
        return element.frame.height <= 160 && element.frame.width <= 900
    }
}
