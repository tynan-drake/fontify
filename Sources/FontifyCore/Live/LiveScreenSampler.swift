import Foundation
import CoreGraphics
@preconcurrency import ScreenCaptureKit
import AppKit

public struct CapturedRegion: Sendable {
    public let image: CGImage
    public let outerMarginPx: Int
    public let scaleFactor: Double
    public let sourceRectAX: CGRect

    public init(image: CGImage, outerMarginPx: Int, scaleFactor: Double, sourceRectAX: CGRect) {
        self.image = image
        self.outerMarginPx = outerMarginPx
        self.scaleFactor = scaleFactor
        self.sourceRectAX = sourceRectAX
    }
}

/// Captures live screen regions and full displays via ScreenCaptureKit,
/// automatically excluding Fontify's own overlay windows.
public actor LiveScreenSampler {
    private var cachedContent: SCShareableContent?
    private var lastContentFetch: Date = .distantPast
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    public init() {}

    /// Invalidates cached SCShareableContent (call when starting/ending a session or switching spaces).
    public func invalidateCache() {
        cachedContent = nil
        lastContentFetch = .distantPast
    }

    private func shareableContent() async throws -> SCShareableContent {
        if let cached = cachedContent, Date().timeIntervalSince(lastContentFetch) < 10.0 {
            return cached
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        cachedContent = content
        lastContentFetch = Date()
        return content
    }

    /// Captures an AX-space screen rectangle (with optional outer margin in points for border/corner-radius detection).
    public func captureRegion(
        axRect: CGRect,
        outerMarginPt: CGFloat = 4.0
    ) async throws -> CapturedRegion? {
        guard CGPreflightScreenCaptureAccess() else { return nil }
        guard axRect.width >= 2, axRect.height >= 2 else { return nil }

        let content = try await shareableContent()

        // Locate the display containing the rect center
        let center = CGPoint(x: axRect.midX, y: axRect.midY)
        guard let display = content.displays.first(where: { $0.frame.contains(center) }) ?? content.displays.first else {
            return nil
        }

        let displayFrame = display.frame
        let scale = displayScaleFactor(for: display.displayID)

        // Expand slightly to capture exterior background around corners, clamped to display bounds
        let expanded = axRect.insetBy(dx: -outerMarginPt, dy: -outerMarginPt)
        let clamped = expanded.intersection(displayFrame)
        guard clamped.width >= 2, clamped.height >= 2 else { return nil }

        // Convert to display-local top-left coordinates
        let localRect = CGRect(
            x: clamped.minX - displayFrame.minX,
            y: clamped.minY - displayFrame.minY,
            width: clamped.width,
            height: clamped.height
        )

        let ownApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        config.width = max(2, Int((localRect.width * scale).rounded()))
        config.height = max(2, Int((localRect.height * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.capturesAudio = false

        let cgImage = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        // Compute actual margin in pixels if it wasn't clipped
        let actualMarginPt = min(
            axRect.minX - clamped.minX,
            axRect.minY - clamped.minY,
            clamped.maxX - axRect.maxX,
            clamped.maxY - axRect.maxY
        )
        let marginPx = max(0, Int((actualMarginPt * scale).rounded()))

        return CapturedRegion(
            image: cgImage,
            outerMarginPx: marginPx,
            scaleFactor: scale,
            sourceRectAX: clamped
        )
    }

    /// Captures the entire display containing the given AX point (used for one-click "Freeze to Screenshot Inspector").
    public func captureDisplay(containingAXPoint point: CGPoint? = nil) async throws -> (image: CGImage, scaleFactor: Double)? {
        guard CGPreflightScreenCaptureAccess() else { return nil }

        let content = try await shareableContent()
        let display: SCDisplay?
        if let pt = point {
            display = content.displays.first(where: { $0.frame.contains(pt) }) ?? content.displays.first
        } else {
            display = content.displays.first
        }
        guard let targetDisplay = display else { return nil }

        let scale = displayScaleFactor(for: targetDisplay.displayID)
        let ownApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: targetDisplay, excludingApplications: ownApps, exceptingWindows: [])

        let config = SCStreamConfiguration()
        config.width = max(2, Int((Double(targetDisplay.width) * scale).rounded()))
        config.height = max(2, Int((Double(targetDisplay.height) * scale).rounded()))
        config.scalesToFit = false
        config.showsCursor = false
        config.capturesAudio = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        return (image, scale)
    }

    private func displayScaleFactor(for displayID: CGDirectDisplayID) -> Double {
        if let mode = CGDisplayCopyDisplayMode(displayID) {
            let pixelW = Double(mode.pixelWidth)
            let pointW = Double(mode.width)
            if pointW > 0 {
                return max(1.0, (pixelW / pointW * 2.0).rounded() / 2.0)
            }
        }
        return 2.0
    }
}
