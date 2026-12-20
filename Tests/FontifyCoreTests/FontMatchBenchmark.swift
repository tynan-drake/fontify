import XCTest
import AppKit
@testable import FontifyCore

/// Font-matching accuracy on text drawn by Chrome, where the right answer is what Chrome reports.
/// Regenerate the samples with `scripts/render-font-corpus.mjs`.
///
/// Drawing the samples with CoreText instead would overstate accuracy, since the matcher draws its
/// own candidates that way.
final class FontMatchBenchmark: XCTestCase {
    private struct Sample: Decodable {
        let image, kind, text, postScriptName, requested: String
        let size: Double

        var family: String {
            if requested == "system-ui" { return "SF Pro" }
            return NSFont(name: postScriptName, size: 12)?.familyName ?? requested
        }
    }

    private struct Tally {
        var total = 0, first = 0, topThree = 0, size = 0
        func percent(_ n: Int) -> Int { Int((Double(n) / Double(max(total, 1)) * 100).rounded()) }
    }

    private func samples() throws -> [(Sample, CGImage)] {
        let folder = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/BrowserText", withExtension: nil))
        let rows = try JSONDecoder().decode(
            [Sample].self, from: Data(contentsOf: folder.appendingPathComponent("corpus.json"))
        )
        return try rows.map { row in
            let image = try XCTUnwrap(NSImage(contentsOf: folder.appendingPathComponent(row.image)))
            return (row, try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        }
    }

    private func run(_ label: String, analyze: (Sample, CGImage) -> TypographyInfo?) throws -> Tally {
        var all = Tally(), kinds: [String: Tally] = [:], misses: [String] = []
        for (sample, image) in try samples() {
            let result = analyze(sample, image)
            let names = result?.topMatches.map(\.familyName) ?? []
            func count(_ t: inout Tally) {
                t.total += 1
                if names.first == sample.family { t.first += 1 }
                if names.contains(sample.family) { t.topThree += 1 }
                if let size = result?.sizePt, abs(size - sample.size) <= 0.5 { t.size += 1 }
            }
            count(&all)
            count(&kinds[sample.kind, default: Tally()])
            if names.first != sample.family {
                misses.append("\(sample.family) \(sample.size)pt \(sample.kind): read '\(result?.textSample ?? "-")', got \(names)")
            }
        }
        for (name, t) in kinds.sorted(by: { $0.key < $1.key }) + [("all", all)] {
            print("\(label) \(name): first \(t.percent(t.first))%, top three \(t.percent(t.topThree))%, size \(t.percent(t.size))% of \(t.total)")
        }
        misses.forEach { print("  miss: \($0)") }
        return all
    }

    /// What hovering over a Chromium app provides: the text and the exact size.
    func testLiveHoverAccuracy() throws {
        let matcher = LocalFontMatcher()
        let t = try run("live") { sample, image in
            matcher.analyzeTypography(cgImage: image, knownText: sample.text, knownSizePt: sample.size, fastMode: true)
        }
        XCTAssertGreaterThanOrEqual(t.percent(t.first), 85)
        XCTAssertGreaterThanOrEqual(t.percent(t.topThree), 92)
    }

    /// What a screenshot provides: pixels only.
    func testScreenshotAccuracy() throws {
        let matcher = LocalFontMatcher()
        let t = try run("screenshot") { _, image in matcher.analyzeTypography(cgImage: image) }
        XCTAssertGreaterThanOrEqual(t.percent(t.first), 70)
        XCTAssertGreaterThanOrEqual(t.percent(t.topThree), 80)
    }
}
