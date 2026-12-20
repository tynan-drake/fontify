import XCTest
import CoreGraphics
import CoreText
import AppKit
@testable import FontifyCore

final class FontifyCoreTests: XCTestCase {

    // MARK: - Color & Contrast

    func testColorFormatsAndWCAGContrast() {
        let black = RGBAColor(r8: 0, g8: 0, b8: 0)
        let white = RGBAColor(r8: 255, g8: 255, b8: 255)
        let blue = RGBAColor(r8: 10, g8: 132, b8: 255)

        XCTAssertEqual(black.hexString, "#000000")
        XCTAssertEqual(white.hexString, "#FFFFFF")
        XCTAssertEqual(blue.hexString, "#0A84FF")
        XCTAssertEqual(blue.rgbString, "rgb(10, 132, 255)")

        let maxContrast = black.contrastRatio(with: white)
        XCTAssertEqual(maxContrast, 21.0, accuracy: 0.05)
        XCTAssertEqual(ContrastGrade.grade(for: maxContrast), .aaa)

        let lowContrast = white.contrastRatio(with: RGBAColor(r8: 220, g8: 220, b8: 220))
        XCTAssertEqual(ContrastGrade.grade(for: lowContrast), .fail)
    }

    // MARK: - Spacing Guides

    func testSpacingGuidesContainerAndSiblings() {
        let container = CGRect(x: 0, y: 0, width: 200, height: 100)
        let child = CGRect(x: 16, y: 12, width: 100, height: 40)

        let padGuides = SpacingInfo.guidesBetween(source: child, target: container)
        XCTAssertEqual(padGuides.count, 4)
        let byID = Dictionary(uniqueKeysWithValues: padGuides.map { ($0.id, $0.distancePt) })
        XCTAssertEqual(byID["pad-left"], 16)
        XCTAssertEqual(byID["pad-top"], 12)
        XCTAssertEqual(byID["pad-right"], 84)
        XCTAssertEqual(byID["pad-bottom"], 48)

        let leftBtn = CGRect(x: 20, y: 20, width: 80, height: 32)
        let rightBtn = CGRect(x: 112, y: 20, width: 80, height: 32)
        let siblingGuides = SpacingInfo.guidesBetween(source: leftBtn, target: rightBtn)
        XCTAssertEqual(siblingGuides.count, 1)
        XCTAssertEqual(siblingGuides.first?.distancePt, 12)
        XCTAssertEqual(siblingGuides.first?.axis, .horizontal)
    }

    // MARK: - Surface Analysis (Fill, Border, Corner Radius, Foreground)

    func testSurfaceAnalyzerDetectsFillBorderAndCornerRadius() throws {
        // Render a 2x Retina rounded button: 160x48 pt (320x96 px) with 12pt corner radius, 2pt border, on white exterior
        let scale: CGFloat = 2.0
        let marginPt: CGFloat = 6.0
        let btnW: CGFloat = 160
        let btnH: CGFloat = 48
        let totalW = Int((btnW + 2 * marginPt) * scale)
        let totalH = Int((btnH + 2 * marginPt) * scale)

        let image = try renderCanvas(width: totalW, height: totalH) { ctx in
            // Exterior white background
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

            // Button rect
            let rect = CGRect(
                x: marginPt * scale,
                y: marginPt * scale,
                width: btnW * scale,
                height: btnH * scale
            )
            let radius = 12.0 * scale
            let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

            // Blue fill (#0A84FF)
            ctx.addPath(path)
            ctx.setFillColor(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 1.0, alpha: 1.0)
            ctx.fillPath()

            // Dark navy border (2pt = 4px)
            let borderInset = 2.0
            let strokePath = CGPath(
                roundedRect: rect.insetBy(dx: borderInset, dy: borderInset),
                cornerWidth: radius - borderInset,
                cornerHeight: radius - borderInset,
                transform: nil
            )
            ctx.addPath(strokePath)
            ctx.setStrokeColor(red: 0.05, green: 0.15, blue: 0.45, alpha: 1.0)
            ctx.setLineWidth(4.0)
            ctx.strokePath()

            // White text inside
            let font = NSFont.systemFont(ofSize: 16 * scale, weight: .semibold)
            let attr = NSAttributedString(string: "Continue", attributes: [
                .font: font,
                .foregroundColor: NSColor.white
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: rect.minX + 60, y: rect.minY + 34)
            CTLineDraw(line, ctx)
        }

        let buffer = try XCTUnwrap(PixelBuffer(cgImage: image))
        let analyzer = SurfaceAnalyzer()
        let surface = analyzer.analyze(
            buffer: buffer,
            outerMarginPx: Int(marginPt * scale),
            scaleFactor: Double(scale)
        )

        let bg = try XCTUnwrap(surface.background)
        XCTAssertEqual(bg.r8, 10, accuracy: 8)
        XCTAssertEqual(bg.g8, 132, accuracy: 8)
        XCTAssertEqual(bg.b8, 255, accuracy: 8)

        let fg = try XCTUnwrap(surface.foreground)
        XCTAssertGreaterThan(fg.r8, 230)
        XCTAssertGreaterThan(fg.g8, 230)
        XCTAssertGreaterThan(fg.b8, 230)

        XCTAssertNotNil(surface.border)
        if let r = surface.cornerRadiusPt {
            XCTAssertEqual(r, 12.0, accuracy: 3.5)
        } else {
            XCTFail("Expected corner radius to be detected")
        }
    }

    // MARK: - Local Offline Font Matcher

    func testLocalFontMatcherIdentifiesSizeAndFontFamily() throws {
        // Render "Georgia" at 24pt @2x (48px) on white background
        let scale: CGFloat = 2.0
        let font = try XCTUnwrap(NSFont(name: "Georgia", size: 24.0 * scale))

        let image = try renderCanvas(width: 440, height: 110) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 440, height: 110))

            let attr = NSAttributedString(string: "Settings & Type", attributes: [
                .font: font,
                .foregroundColor: NSColor.black
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 24, y: 36)
            CTLineDraw(line, ctx)
        }

        let matcher = LocalFontMatcher()
        let typo = try XCTUnwrap(matcher.analyzeTypography(
            cgImage: image,
            knownText: "Settings & Type",
            scaleFactor: Double(scale),
            runFontMatching: true
        ))

        let sizePt = try XCTUnwrap(typo.sizePt)
        XCTAssertEqual(sizePt, 24.0, accuracy: 0.5)
        XCTAssertFalse(typo.topMatches.isEmpty)

        // Georgia should appear in Top 3 matches!
        let topNames = typo.topMatches.map(\.familyName)
        XCTAssertTrue(
            topNames.contains("Georgia"),
            "Expected Georgia in top 3 matches, got: \(topNames)"
        )
    }

    func testLocalFontMatcherConsistencyAcrossTwoElementsWithSameFont() throws {
        let scale: CGFloat = 2.0
        let fontA = NSFont.systemFont(ofSize: 14.0, weight: .regular)
        let fontB = NSFont.systemFont(ofSize: 17.0, weight: .semibold)

        let imgA = try renderCanvas(width: 340, height: 80) { ctx in
            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.97, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 340, height: 80))
            ctx.scaleBy(x: scale, y: scale)
            let attr = NSAttributedString(string: "General Settings", attributes: [
                .font: fontA,
                .foregroundColor: NSColor.black
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 10, y: 13)
            CTLineDraw(line, ctx)
        }

        let imgB = try renderCanvas(width: 360, height: 90) { ctx in
            ctx.setFillColor(red: 0.11, green: 0.12, blue: 0.14, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 90))
            ctx.scaleBy(x: scale, y: scale)
            let attr = NSAttributedString(string: "Appearance", attributes: [
                .font: fontB,
                .foregroundColor: NSColor.white
            ])
            let line = CTLineCreateWithAttributedString(attr)
            ctx.textPosition = CGPoint(x: 10, y: 13)
            CTLineDraw(line, ctx)
        }

        let matcher = LocalFontMatcher()
        // Pass intentionally mismatched AX description to verify Vision OCR takes priority
        let resA = try XCTUnwrap(matcher.analyzeTypography(
            cgImage: imgA,
            knownText: "Sidebar button, General Settings",
            scaleFactor: Double(scale),
            runFontMatching: true
        ))
        let resB = try XCTUnwrap(matcher.analyzeTypography(
            cgImage: imgB,
            knownText: "Header title",
            scaleFactor: Double(scale),
            runFontMatching: true
        ))

        XCTAssertEqual(resA.fontFamily, "SF Pro")
        XCTAssertEqual(
            resA.fontFamily, resB.fontFamily,
            "Expected same font family across light/dark elements, got \(resA.fontFamily ?? "nil") vs \(resB.fontFamily ?? "nil")"
        )
    }

    func testLocalFontMatcherIdentifiesAbletonSansAndAvenirNextWithoutSFProBias() throws {
        FontCatalog.shared.scanApplicationsFolder()
        let matcher = LocalFontMatcher()
        let scale: CGFloat = 2.0

        // 1. Avenir Next (no priors)
        let avenir = try XCTUnwrap(NSFont(name: "AvenirNext-Medium", size: 18.0 * scale))
        let avenirImg = try renderCanvas(width: 400, height: 90) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 90))
            let attr = NSAttributedString(string: "Browser & Library", attributes: [
                .font: avenir,
                .foregroundColor: NSColor.black
            ])
            ctx.textPosition = CGPoint(x: 20, y: 28)
            CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
        }
        let avenirRes = try XCTUnwrap(matcher.analyzeTypography(cgImage: avenirImg, scaleFactor: Double(scale), runFontMatching: true))
        XCTAssertEqual(avenirRes.fontFamily, "Avenir Next", "Expected Avenir Next #1, got \(avenirRes.topMatches.map { "\($0.familyName)(\($0.percentageText))" })")

        // 2. Ableton Sans (if Ableton Live is installed on this machine)
        if let abletonFont = NSFont(name: "AbletonSans-Medium", size: 13.0 * scale) ?? NSFont(name: "AbletonSans-Regular", size: 13.0 * scale) {
            let abletonImg = try renderCanvas(width: 420, height: 76) { ctx in
                ctx.setFillColor(red: 0.22, green: 0.22, blue: 0.22, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 420, height: 76))
                let attr = NSAttributedString(string: "Audio Effects Compressor", attributes: [
                    .font: abletonFont,
                    .foregroundColor: NSColor(white: 0.92, alpha: 1)
                ])
                ctx.textPosition = CGPoint(x: 20, y: 24)
                CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
            }
            let abletonRes = try XCTUnwrap(matcher.analyzeTypography(cgImage: abletonImg, scaleFactor: Double(scale), runFontMatching: true))
            let family = abletonRes.fontFamily ?? ""
            XCTAssertTrue(
                family.localizedCaseInsensitiveContains("Ableton"),
                "Expected Ableton Sans #1, got \(abletonRes.topMatches.map { "\($0.familyName)(\($0.percentageText))" })"
            )
        }
    }

    func testASARWOFF2ExtractionAndStrictAppFontMode() throws {
        // Verify pure-Swift ASAR + WOFF2 extraction on Figma Beta (Inter.var.woff2) if installed
        let figmaURL = URL(fileURLWithPath: "/Applications/Figma Beta.app")
        guard FileManager.default.fileExists(atPath: figmaURL.path) else { return }

        let profile = FontCatalog.shared.registerFontsForApp(bundleURL: figmaURL)
        XCTAssertTrue(
            profile.bundledFamilies.contains("Inter"),
            "Expected Inter extracted from Figma Beta app.asar, got: \(profile.bundledFamilies)"
        )

        // Render text in the ASAR-extracted Inter font and verify Strict App-Font Mode identifies it #1 with App Font badge
        if let interFont = NSFont(name: "Inter", size: 15.0) ??
            NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: "Inter"]), size: 15.0) {
            let scale: CGFloat = 2.0
            let img = try renderCanvas(width: 360, height: 80) { ctx in
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: 360, height: 80))
                ctx.scaleBy(x: scale, y: scale)
                let attr = NSAttributedString(string: "Design Systems", attributes: [
                    .font: interFont,
                    .foregroundColor: NSColor.black
                ])
                ctx.textPosition = CGPoint(x: 10, y: 13)
                CTLineDraw(CTLineCreateWithAttributedString(attr), ctx)
            }

            let matcher = LocalFontMatcher()
            let res = try XCTUnwrap(matcher.analyzeTypography(
                cgImage: img,
                scaleFactor: Double(scale),
                runFontMatching: true,
                appBundleProfile: profile,
                strictAppFonts: true
            ))
            XCTAssertEqual(res.fontFamily, "Inter")
            XCTAssertEqual(res.topMatches.first?.bundledInApp, "Figma Beta")
        }
    }

    // MARK: - Screenshot Scale Guessing & Pipeline

    func testScreenshotScaleGuessing() throws {
        let iphoneImg = try renderCanvas(width: 1179, height: 2556) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 1179, height: 2556))
        }
        XCTAssertEqual(ScreenshotAnalyzer.guessScaleFactor(for: iphoneImg), 3.0)

        let macImg = try renderCanvas(width: 1600, height: 1000) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 1600, height: 1000))
        }
        XCTAssertEqual(ScreenshotAnalyzer.guessScaleFactor(for: macImg), 2.0)

        let smallImg = try renderCanvas(width: 640, height: 480) { ctx in
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
        }
        XCTAssertEqual(ScreenshotAnalyzer.guessScaleFactor(for: smallImg), 1.0)
    }

    // MARK: - Helper

    private func renderCanvas(width: Int, height: Int, draw: (CGContext) -> Void) throws -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: info
        ))
        draw(ctx)
        return try XCTUnwrap(ctx.makeImage())
    }
}
