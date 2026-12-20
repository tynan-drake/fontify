import XCTest
import AppKit
@testable import FontifyCore

/// The parts that decide what to match and whether an app may be asked directly.
final class FontSourceTests: XCTestCase {

    // MARK: - Reconciling OCR with the app's own text

    func testKnownTextCorrectsOCR() {
        XCTAssertEqual(
            LocalFontMatcher.locate("Genera1 Settlngs", in: "Sidebar button, General Settings"),
            .init(text: "General Settings", following: "")
        )
        XCTAssertNil(LocalFontMatcher.locate("Appearance", in: "Header title"))
    }

    func testWrappedLineIsFoundInsideItsParagraph() {
        let found = LocalFontMatcher.locate("you receive and how", in: "Choose which notifications\n  you receive and how often")
        XCTAssertEqual(found?.text, "you receive and how")
        XCTAssertEqual(found?.following, " often")
    }

    func testCutOffLabelIsTriedWithEllipsis() {
        let known = LocalFontMatcher.Located(text: "Quarterly plann", following: "ing note")
        XCTAssertEqual(LocalFontMatcher.spellings(known, readAs: "Quarterly plann…").first, "Quarterly plann…")
        XCTAssertEqual(LocalFontMatcher.spellings(known, readAs: "Quarterly plann").first, "Quarterly plann")
        XCTAssertEqual(LocalFontMatcher.spellings(.init(text: "Save", following: ""), readAs: "Save"), ["Save"])
        XCTAssertEqual(LocalFontMatcher.joinEllipsis("notes .."), "notes…")
        XCTAssertEqual(LocalFontMatcher.joinEllipsis("Done."), "Done.")
    }

    // MARK: - System font names

    func testPrivateSystemFontNames() {
        let name = AccessibilityInspector.displayFamily(forSystemName:)
        XCTAssertEqual(name(".SFNS-Regular"), "SF Pro")
        XCTAssertEqual(name(".SFNSMono-Regular"), "SF Mono")
        XCTAssertEqual(name(".AppleSystemUIFontMonospaced-Bold"), "SF Mono")
        XCTAssertEqual(name(".NewYork-Regular"), "New York")
        XCTAssertEqual(name("Avenir Next"), "Avenir Next")
    }

    // MARK: - Electron safety checks

    private func electronBinary(fuses: [String]) -> Data {
        fuses.reduce(into: Data("header".utf8)) { data, wire in
            data += Data("dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX".utf8) + [1, UInt8(wire.utf8.count)] + Data(wire.utf8)
        }
    }

    func testInspectFuseMustBeOnInEveryArchitecture() {
        XCTAssertTrue(ElectronFontInspector.inspectFuseIsOn(in: electronBinary(fuses: ["101100011"])))
        XCTAssertTrue(ElectronFontInspector.inspectFuseIsOn(in: electronBinary(fuses: ["1011", "1011"])))
        XCTAssertFalse(ElectronFontInspector.inspectFuseIsOn(in: electronBinary(fuses: ["010011001"])))
        XCTAssertFalse(ElectronFontInspector.inspectFuseIsOn(in: electronBinary(fuses: ["1011", "1010"])))
        XCTAssertFalse(ElectronFontInspector.inspectFuseIsOn(in: Data("not electron".utf8)))
    }

    /// SIGUSR1 kills a process without a handler, so one must never be reported as safe.
    func testProcessWithoutHandlerIsNotSignalled() throws {
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        defer { sleeper.terminate() }
        XCTAssertFalse(ElectronFontInspector.handlesInspectSignal(sleeper.processIdentifier))

        let previous = signal(SIGUSR1) { _ in }
        defer { signal(SIGUSR1, previous) }
        XCTAssertTrue(ElectronFontInspector.handlesInspectSignal(getpid()))
    }

    func testElectronAnswerMustMatchTheHoveredText() throws {
        let json = #"{"family":"Georgia","postScriptName":"Georgia-Bold","text":"Project title","size":22,"weight":600,"italic":false,"tracking":-0.22,"lineHeight":null}"#
        let typo = try XCTUnwrap(ElectronFontInspector.typography(fromJSON: json, expectedText: "PROJECT TITLE"))
        XCTAssertEqual(typo.fontFamily, "Georgia")
        XCTAssertEqual(typo.sizePt, 22)
        XCTAssertEqual(typo.weight, .semibold)
        XCTAssertEqual(try XCTUnwrap(typo.letterSpacingEm), -0.01, accuracy: 0.0001)
        XCTAssertTrue(typo.confidence.isExact)

        XCTAssertNil(ElectronFontInspector.typography(fromJSON: json, expectedText: "Something else"))
        XCTAssertNil(ElectronFontInspector.typography(fromJSON: "", expectedText: nil))
    }
}
