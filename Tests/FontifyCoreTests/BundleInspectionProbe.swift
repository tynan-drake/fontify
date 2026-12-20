import XCTest
@testable import FontifyCore

/// Confirms bundled-font discovery against whatever real apps are installed on this machine.
/// Skips cleanly when none of the probed apps are present.
final class BundleInspectionProbe: XCTestCase {
    func testDiscoversBundledFontsAndCSSFamilies() throws {
        let fm = FileManager.default
        let candidates = (try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: "/Applications"),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ))?.filter { $0.pathExtension == "app" } ?? []

        try XCTSkipIf(candidates.isEmpty, "No apps in /Applications")

        var withFonts = 0
        var withCSS = 0
        for app in candidates {
            let profile = AppBundleInspector.shared.inspectAppBundle(at: app)
            guard !profile.bundledFamilies.isEmpty || !profile.declaredCSSFamilies.isEmpty else { continue }
            if !profile.bundledFamilies.isEmpty { withFonts += 1 }
            if !profile.declaredCSSFamilies.isEmpty { withCSS += 1 }
            print("\(profile.appName):")
            if !profile.bundledFamilies.isEmpty {
                print("   bundled: \(profile.bundledFamilies.prefix(8).joined(separator: ", "))")
            }
            if !profile.declaredCSSFamilies.isEmpty {
                print("   css:     \(profile.declaredCSSFamilies.prefix(10).joined(separator: ", "))")
            }
        }
        print("--- \(withFonts) apps with bundled font files, \(withCSS) with CSS-declared families ---")
    }

    func testCSSFamilyExtraction() {
        let css = """
        @font-face{font-family:'Inter';src:url(inter.woff2) format('woff2')}
        :root{--font-sans:Inter,-apple-system,BlinkMacSystemFont,"Segoe UI",sans-serif;--font-size-sm:13px}
        .title{font-family:"SF Pro Display",system-ui;font-weight:600}
        .mono{font-family:var(--font-mono)}
        """
        let families = AppBundleInspector.extractCSSFamilies(from: css)
        XCTAssertTrue(families.contains("Inter"), "missed @font-face family")
        XCTAssertTrue(families.contains("Segoe UI"), "missed quoted stack entry")
        XCTAssertTrue(families.contains("SF Pro Display"), "missed rule font-family")
        XCTAssertFalse(families.contains("sans-serif"), "generic leaked through")
        XCTAssertFalse(families.contains("system-ui"), "generic leaked through")
        XCTAssertFalse(families.contains("-apple-system"), "generic leaked through")
        XCTAssertFalse(families.contains(where: { $0.contains("var(") }), "var() reference leaked through")
        XCTAssertFalse(families.contains("13px"), "size token leaked through")
    }
}
