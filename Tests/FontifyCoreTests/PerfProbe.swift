import XCTest
import AppKit
import CoreText
@testable import FontifyCore

/// Guards live-hover latency: every installed face is drawn and compared on each hover.
final class PerfProbe: XCTestCase {
    private func sample(_ text: String, _ psName: String, _ size: Double) throws -> CGImage {
        let font = try XCTUnwrap(NSFont(name: psName, size: size * 2))
        let attr = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: NSColor.black
        ])
        let line = CTLineCreateWithAttributedString(attr)
        var a: CGFloat = 0, d: CGFloat = 0, l: CGFloat = 0
        let w = CTLineGetTypographicBounds(line, &a, &d, &l)
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: Int(w + 28), height: Int(a + d + 28), bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        ctx.textPosition = CGPoint(x: 14, y: 14 + d)
        CTLineDraw(line, ctx)
        return try XCTUnwrap(ctx.makeImage())
    }

    func testHoverLatency() throws {
        let matcher = LocalFontMatcher()
        let images = try [
            sample("Settings", "Helvetica", 13),
            sample("Dashboard", "Georgia", 15),
            sample("Agenda", "Verdana", 18)
        ]

        // Load the installed faces, as a running session would have.
        for img in images {
            _ = matcher.analyzeTypography(cgImage: img, scaleFactor: 2.0, fastMode: true)
        }

        var timings: [Double] = []
        for img in images {
            for _ in 0..<3 {
                let start = DispatchTime.now().uptimeNanoseconds
                _ = matcher.analyzeTypography(cgImage: img, scaleFactor: 2.0, fastMode: true)
                timings.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            }
        }

        let sorted = timings.sorted()
        let median = sorted[sorted.count / 2]
        let worst = sorted.last ?? 0
        print("hover latency (fastMode, warm): median \(String(format: "%.0f", median))ms, worst \(String(format: "%.0f", worst))ms")

        // Typography enrichment runs async off the 60fps AX path, so the budget is "feels
        // instant" rather than a frame deadline.
        XCTAssertLessThan(median, 250, "Live hover typography got too slow")
    }
}
