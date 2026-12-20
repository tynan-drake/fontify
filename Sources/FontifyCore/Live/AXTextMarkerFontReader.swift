import Foundation
import ApplicationServices
import AppKit
import os

/// Reads font information out of web content through the AX "text marker" attributes.
///
/// What comes back depends on the engine:
/// - WebKit (Safari, WKWebView) reports family, PostScript name and size: a complete answer.
/// - Chromium (Chrome, Electron) reports size, bold, italic and colour but never the family or
///   name (crbug.com/41456329), so the family still has to come from somewhere else.
///
/// Native AppKit controls answer `AXAttributedStringForRange`, which `AccessibilityInspector`
/// already uses. Web content implements a text-marker family instead:
///
/// - `AXStartTextMarkerForBounds` / `AXEndTextMarkerForBounds` (param: `AXValue` CGRect, screen coords)
/// - `AXTextMarkerRangeForUnorderedTextMarkers` (param: `[marker, marker]`)
/// - `AXTextMarkerRangeForUIElement` (param: the element)
/// - `AXAttributedStringForTextMarkerRange` (param: marker range) -> `NSAttributedString`
///
/// The returned attributed string carries `NSAccessibilityFontTextAttribute` ("AXFont"), a dict of
/// whichever of `AXFontName` / `AXFontFamily` / `AXFontSize` the engine fills in.
///
/// Markers are opaque `CFTypeRef`s here: we only shuttle them between AX calls and never decode
/// their bytes, so no private C symbols are linked.
public enum AXTextMarkerFontReader {

    // MARK: - Attribute names

    private static let attrStartMarkerForBounds = "AXStartTextMarkerForBounds"
    private static let attrEndMarkerForBounds = "AXEndTextMarkerForBounds"
    private static let attrRangeForUnordered = "AXTextMarkerRangeForUnorderedTextMarkers"
    private static let attrRangeForUIElement = "AXTextMarkerRangeForUIElement"
    private static let attrAttributedStringForRange = "AXAttributedStringForTextMarkerRange"

    /// Attribute keys that may carry the font dictionary inside the attributed string.
    private static let fontAttributeKeys = ["AXFont", "AXFontText"]

    // MARK: - Result

    /// Not `Sendable`: `resolvedFont` is an `NSFont`, and readings never leave the AX thread
    /// that produced them — they are converted to `TypographyInfo` immediately.
    public struct Reading {
        public let fontFamily: String?
        public let postScriptName: String?
        public let sizePt: Double?
        public let isBold: Bool
        public let isItalic: Bool
        public let foreground: RGBAColor?
        public let background: RGBAColor?
        /// Resolved `NSFont` when the PostScript name could be instantiated locally.
        public let resolvedFont: NSFont?
        /// The text the attributes were read from, for display/verification.
        public let textSample: String?
    }

    // MARK: - Public entry point

    /// Attempts to read font attributes for the text of `element`.
    ///
    /// Support is judged per element, not per app: a browser's toolbar has no text markers while
    /// the page below it does.
    ///
    /// - Parameters:
    ///   - element: The hovered AX element (usually `AXStaticText` or its container).
    ///   - axFrame: The element frame in AX/CG coordinates (top-left origin).
    /// - Returns: `nil` when the element exposes no text markers or no font attribute.
    public static func read(element: AXUIElement, axFrame: CGRect) -> Reading? {
        guard let host = findMarkerHost(startingAt: element) else { return nil }
        guard let range = markerRange(host: host, element: element, axFrame: axFrame) else {
            return nil
        }
        guard let attrStr = attributedString(host: host, markerRange: range), attrStr.length > 0 else {
            return nil
        }
        return reading(from: attrStr)
    }

    // MARK: - Finding an element that implements the text-marker attributes

    /// Walks up from `element` looking for the nearest ancestor that advertises
    /// `AXAttributedStringForTextMarkerRange`. Both engines implement it on nearly every node, so
    /// a short walk is enough and keeps hovering over native controls cheap.
    private static func findMarkerHost(startingAt element: AXUIElement) -> AXUIElement? {
        var cursor: AXUIElement? = element
        for _ in 0..<3 {
            guard let node = cursor else { break }
            if parameterizedAttributeNames(node).contains(attrAttributedStringForRange) {
                return node
            }
            cursor = parent(of: node)
        }
        return nil
    }

    private static func parameterizedAttributeNames(_ element: AXUIElement) -> Set<String> {
        var names: CFArray?
        guard AXUIElementCopyParameterizedAttributeNames(element, &names) == .success,
              let list = names as? [String] else {
            return []
        }
        return Set(list)
    }

    // MARK: - Building a text-marker range

    private static func markerRange(host: AXUIElement, element: AXUIElement, axFrame: CGRect) -> CFTypeRef? {
        let available = parameterizedAttributeNames(host)

        // 1. Cheapest and most precise: ask directly for the element's own range.
        if available.contains(attrRangeForUIElement),
           let range = copyParameterized(host, attrRangeForUIElement, element as CFTypeRef) {
            return range
        }

        // 2. Derive from the element's on-screen bounds.
        //    Chromium converts the parameter with `ScreenRectFromNSRect`, i.e. it expects Cocoa
        //    bottom-left screen coordinates. WebKit has historically been less consistent, so try
        //    the Cocoa rect first and fall back to the raw AX (top-left) rect.
        if available.contains(attrStartMarkerForBounds), available.contains(attrEndMarkerForBounds) {
            let cocoaRect = AccessibilityInspector.axToCocoaRect(axFrame)
            for candidateRect in [cocoaRect, axFrame] {
                var rect = candidateRect
                guard let rectValue = AXValueCreate(.cgRect, &rect) else { continue }

                guard let startMarker = copyParameterized(host, attrStartMarkerForBounds, rectValue),
                      let endMarker = copyParameterized(host, attrEndMarkerForBounds, rectValue) else {
                    continue
                }

                if available.contains(attrRangeForUnordered) {
                    let pair = [startMarker, endMarker] as CFArray
                    if let range = copyParameterized(host, attrRangeForUnordered, pair) {
                        return range
                    }
                }
            }
        }

        // No whole-document fallback: it would report the page's main font for this element.
        return nil
    }

    private static func attributedString(host: AXUIElement, markerRange: CFTypeRef) -> NSAttributedString? {
        guard let raw = copyParameterized(host, attrAttributedStringForRange, markerRange) else {
            return nil
        }
        return raw as? NSAttributedString
    }

    // MARK: - Decoding attributes

    /// Picks the attribute run that covers the most characters, so a short styled fragment
    /// (a link, a bold word) doesn't misrepresent the element's dominant font.
    private static func reading(from attrStr: NSAttributedString) -> Reading? {
        let fullRange = NSRange(location: 0, length: attrStr.length)

        var bestAttrs: [NSAttributedString.Key: Any]?
        var bestLength = 0

        attrStr.enumerateAttributes(in: fullRange, options: []) { attrs, range, _ in
            guard range.length > bestLength else { return }
            guard containsFontInfo(attrs) else { return }
            bestLength = range.length
            bestAttrs = attrs
        }

        guard let attrs = bestAttrs else { return nil }

        var family: String?
        var psName: String?
        var sizePt: Double?
        var bold = false
        var italic = false
        var resolved: NSFont?

        if let font = attrs[.font] as? NSFont {
            resolved = font
            family = font.familyName ?? font.fontName
            psName = font.fontName
            sizePt = Double(font.pointSize)
            let symbolic = font.fontDescriptor.symbolicTraits
            bold = symbolic.contains(.bold)
            italic = symbolic.contains(.italic)
        } else if let dict = fontDictionary(in: attrs) {
            psName = dict["AXFontName"] as? String
            family = (dict["AXFontFamily"] as? String) ?? psName
            sizePt = (dict["AXFontSize"] as? NSNumber)?.doubleValue
            bold = (dict["AXFontBold"] as? NSNumber)?.boolValue ?? false
            italic = (dict["AXFontItalic"] as? NSNumber)?.boolValue ?? false
            if let psName, let sizePt {
                resolved = NSFont(name: psName, size: sizePt)
            }
        }

        // Chromium also exposes bold/italic as standalone run attributes on macOS 26+.
        if let b = attrs[NSAttributedString.Key("AXFontBold")] as? NSNumber { bold = bold || b.boolValue }
        if let i = attrs[NSAttributedString.Key("AXFontItalic")] as? NSNumber { italic = italic || i.boolValue }

        guard family != nil || psName != nil || sizePt != nil else { return nil }

        return Reading(
            fontFamily: family,
            postScriptName: psName,
            sizePt: sizePt,
            isBold: bold,
            isItalic: italic,
            foreground: color(in: attrs, nsKey: .foregroundColor, axKey: "AXForegroundColor"),
            background: color(in: attrs, nsKey: .backgroundColor, axKey: "AXBackgroundColor"),
            resolvedFont: resolved,
            textSample: String(attrStr.string.prefix(120))
        )
    }

    private static func containsFontInfo(_ attrs: [NSAttributedString.Key: Any]) -> Bool {
        if attrs[.font] is NSFont { return true }
        return fontDictionary(in: attrs) != nil
    }

    private static func fontDictionary(in attrs: [NSAttributedString.Key: Any]) -> [String: Any]? {
        for key in fontAttributeKeys {
            if let dict = attrs[NSAttributedString.Key(key)] as? [String: Any], !dict.isEmpty {
                return dict
            }
        }
        return nil
    }

    private static func color(
        in attrs: [NSAttributedString.Key: Any],
        nsKey: NSAttributedString.Key,
        axKey: String
    ) -> RGBAColor? {
        if let ns = attrs[nsKey] as? NSColor {
            return rgba(from: ns)
        }
        guard let raw = attrs[NSAttributedString.Key(axKey)] else { return nil }
        let cf = raw as CFTypeRef
        guard CFGetTypeID(cf) == CGColor.typeID else { return nil }
        // swiftlint:disable:next force_cast
        guard let ns = NSColor(cgColor: (cf as! CGColor)) else { return nil }
        return rgba(from: ns)
    }

    private static func rgba(from nsColor: NSColor) -> RGBAColor? {
        guard let srgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        return RGBAColor(
            r: Double(srgb.redComponent),
            g: Double(srgb.greenComponent),
            b: Double(srgb.blueComponent),
            a: Double(srgb.alphaComponent)
        )
    }

    // MARK: - Raw AX helpers

    private static func copyAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else {
            return nil
        }
        return value
    }

    private static func copyParameterized(
        _ element: AXUIElement,
        _ name: String,
        _ parameter: CFTypeRef
    ) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            name as CFString,
            parameter,
            &value
        ) == .success else {
            return nil
        }
        return value
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        guard let obj = copyAttribute(element, kAXParentAttribute as String) else { return nil }
        guard CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
        // swiftlint:disable:next force_cast
        return (obj as! AXUIElement)
    }

    // MARK: - Diagnostics

    /// Human-readable dump of what an element exposes, for verifying text-marker support against a
    /// real app. Surfaced through the menu bar "Copy AX Diagnostics" action.
    public static func diagnostics(element: AXUIElement, axFrame: CGRect) -> String {
        var out: [String] = []

        let plain = parameterizedAttributeNames(element).sorted()
        out.append("Element parameterized attributes (\(plain.count)):")
        out.append(plain.isEmpty ? "  <none>" : plain.map { "  \($0)" }.joined(separator: "\n"))

        guard let host = findMarkerHost(startingAt: element) else {
            out.append("\nNo ancestor implements \(attrAttributedStringForRange) — text markers unsupported.")
            return out.joined(separator: "\n")
        }

        let sameAsElement = CFEqual(host, element)
        out.append("\nMarker host: \(sameAsElement ? "the hovered element" : "an ancestor")")

        if !sameAsElement {
            let hostAttrs = parameterizedAttributeNames(host).sorted()
            out.append("Host parameterized attributes (\(hostAttrs.count)):")
            out.append(hostAttrs.map { "  \($0)" }.joined(separator: "\n"))
        }

        guard let range = markerRange(host: host, element: element, axFrame: axFrame) else {
            out.append("\nCould not build a text-marker range for \(axFrame).")
            return out.joined(separator: "\n")
        }
        out.append("\nBuilt a text-marker range: \(CFCopyTypeIDDescription(CFGetTypeID(range)) as String? ?? "?")")

        guard let attrStr = attributedString(host: host, markerRange: range) else {
            out.append("\(attrAttributedStringForRange) returned no attributed string.")
            return out.joined(separator: "\n")
        }

        out.append("Attributed string: \(attrStr.length) chars — \"\(attrStr.string.prefix(60))\"")

        var runIndex = 0
        attrStr.enumerateAttributes(in: NSRange(location: 0, length: attrStr.length), options: []) { attrs, range, _ in
            guard runIndex < 6 else { return }
            runIndex += 1
            let keys = attrs.keys.map(\.rawValue).sorted().joined(separator: ", ")
            out.append("  run \(range.location)..<\(range.location + range.length): [\(keys)]")
            if let dict = fontDictionary(in: attrs) {
                let pairs = dict.keys.sorted().map { "\($0)=\(dict[$0] ?? "")" }.joined(separator: " ")
                out.append("    font dict: \(pairs)")
            }
            if let font = attrs[.font] as? NSFont {
                out.append("    NSFont: \(font.fontName) @ \(font.pointSize)")
            }
        }

        if let reading = reading(from: attrStr) {
            out.append("\nRESOLVED: \(reading.fontFamily ?? "?") / \(reading.postScriptName ?? "?") @ \(reading.sizePt.map { "\($0)pt" } ?? "?pt")")
        } else {
            out.append("\nNo font attribute present in any run — this app exposes text markers but not fonts.")
        }

        return out.joined(separator: "\n")
    }
}
