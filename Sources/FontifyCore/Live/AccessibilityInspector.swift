import Foundation
import ApplicationServices
import AppKit
import CoreGraphics
import os

/// Inspects live macOS UI elements under a screen coordinate using the Accessibility API.
/// Builds a full bidirectional layer stack (drilling down to the deepest leaf child under the cursor
/// and walking up to the window) and supports sibling stepping + Electron AX tree activation.
public final class AccessibilityInspector: @unchecked Sendable {
    private let systemWide = AXUIElementCreateSystemWide()
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private let awakenedPIDs = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

    public init() {}

    /// Converts Cocoa global coordinates (bottom-left primary origin) to AX/CG coordinates (top-left primary origin).
    public static func cocoaToAXPoint(_ cocoaPoint: CGPoint) -> CGPoint {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGPoint(x: cocoaPoint.x, y: primaryHeight - cocoaPoint.y)
    }

    /// Converts AX/CG rect (top-left primary origin) to Cocoa global rect (bottom-left primary origin).
    public static func axToCocoaRect(_ axRect: CGRect) -> CGRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: axRect.minX,
            y: primaryHeight - axRect.maxY,
            width: axRect.width,
            height: axRect.height
        )
    }

    /// Inspects the UI element at the given AX-space (top-left origin) screen coordinate.
    /// - Parameters:
    ///   - axPoint: Screen point in AX top-left coordinates.
    ///   - parentOffset: Layer index from the deepest leaf (`0` = deepest element under cursor, `+1` = parent, etc.).
    ///   - siblingOffset: Horizontal sibling offset (`0` = hit element, `-1` = previous sibling, `+1` = next sibling).
    ///   - scaleFactor: Display backing scale factor at this point.
    public func inspectElement(
        atAXPoint axPoint: CGPoint,
        parentOffset: Int = 0,
        siblingOffset: Int = 0,
        scaleFactor: Double = 2.0
    ) -> InspectedElement? {
        guard AXIsProcessTrusted() else { return nil }

        var hitElement: AXUIElement?
        let err = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(axPoint.x),
            Float(axPoint.y),
            &hitElement
        )
        guard err == .success, let initialHit = hitElement else { return nil }

        // Ignore our own app's UI if somehow hit
        var pid: pid_t = 0
        if AXUIElementGetPid(initialHit, &pid) == .success {
            if pid == ownPID { return nil }
            ensureElectronAccessibilityEnabled(pid: pid)
        }

        // 1. Drill DOWN from initialHit to the deepest visible leaf element containing axPoint
        let deepestLeaf = drillDownToDeepestChild(from: initialHit, containing: axPoint)

        // 2. Walk UP from deepestLeaf to AXWindow to construct the full layer stack [deepest ... window]
        var stack: [AXUIElement] = []
        var cursor: AXUIElement? = deepestLeaf
        var seenFrames: [CGRect] = []
        while let node = cursor, stack.count < 24 {
            if let role = copyStringAttribute(node, kAXRoleAttribute as CFString), role == kAXApplicationRole {
                break
            }
            if let f = copyFrame(of: node), f.width >= 1, f.height >= 1 {
                // Skip exact duplicate-frame wrapper nodes so every ↑/↓ press moves to a meaningful layer
                let isDupFrame = seenFrames.last.map {
                    abs($0.minX - f.minX) < 0.5 && abs($0.minY - f.minY) < 0.5 &&
                    abs($0.width - f.width) < 0.5 && abs($0.height - f.height) < 0.5
                } ?? false
                if !isDupFrame {
                    stack.append(node)
                    seenFrames.append(f)
                }
            }
            cursor = copyParent(of: node)
        }

        guard !stack.isEmpty else { return nil }

        let clampedLayer = min(max(parentOffset, 0), stack.count - 1)
        var element = stack[clampedLayer]

        // 3. Optional sibling stepping (← / →) within the selected layer's parent
        if siblingOffset != 0, let parent = copyParent(of: element) {
            let siblings = copyChildren(of: parent).filter { child in
                guard let f = copyFrame(of: child) else { return false }
                return f.width >= 2 && f.height >= 2
            }
            if siblings.count > 1, let curFrame = copyFrame(of: element),
               let curIdx = siblings.firstIndex(where: {
                   guard let sf = copyFrame(of: $0) else { return false }
                   return abs(sf.minX - curFrame.minX) < 1 && abs(sf.minY - curFrame.minY) < 1 &&
                          abs(sf.width - curFrame.width) < 1 && abs(sf.height - curFrame.height) < 1
               }) {
                let targetIdx = ((curIdx + siblingOffset) % siblings.count + siblings.count) % siblings.count
                element = siblings[targetIdx]
            }
        }

        guard let frame = copyFrame(of: element), frame.width >= 1, frame.height >= 1 else {
            return nil
        }

        let role = copyStringAttribute(element, kAXRoleAttribute as CFString) ?? "AXUnknown"
        let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString)
        let roleDesc = copyStringAttribute(element, kAXRoleDescriptionAttribute as CFString)
            ?? friendlyRoleName(role: role, subrole: subrole)
        let title = copyStringAttribute(element, kAXTitleAttribute as CFString)
        let axDesc = copyStringAttribute(element, kAXDescriptionAttribute as CFString)
        let textValue = extractTextValue(from: element)

        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName

        // Build compact breadcrumb of up to 3 layers around current selection (outer -> inner)
        let breadcrumb = buildBreadcrumb(stack: stack, selectedIndex: clampedLayer)

        // Attempt exact attributed string typography & color extraction (supported by many native AppKit controls)
        var (exactTypography, exactSurface) = extractExactAttributes(from: element, fallbackText: textValue ?? title)

        // Web content exposes fonts through text markers instead: everything in WebKit, and
        // everything but the family in Chromium.
        if exactTypography?.fontFamily == nil {
            if let reading = AXTextMarkerFontReader.read(element: element, axFrame: frame) {
                exactTypography = typographyFromMarkerReading(reading, fallbackText: textValue ?? title) ?? exactTypography
                if exactSurface == nil, reading.foreground != nil || reading.background != nil {
                    exactSurface = SurfaceColorInfo(
                        background: reading.background,
                        foreground: reading.foreground
                    )
                }
            }
        }

        // Compute parent container insets and nearest sibling spacing guides
        let spacing = computeSpacing(for: element, frame: frame)

        return InspectedElement(
            id: "\(pid)-\(role)-\(Int(frame.minX))-\(Int(frame.minY))-\(Int(frame.width))-\(Int(frame.height))-\(clampedLayer)-\(siblingOffset)",
            frame: frame,
            scaleFactor: scaleFactor,
            role: role,
            roleDescription: roleDesc.capitalized,
            appName: appName,
            processID: pid,
            title: title ?? axDesc,
            textValue: textValue,
            source: .accessibility,
            typography: exactTypography,
            surface: exactSurface,
            spacing: spacing,
            hierarchyDepth: clampedLayer,
            layerCount: stack.count,
            layerBreadcrumb: breadcrumb
        )
    }

    /// Enables Chromium/Electron's lazy Accessibility tree (`AXManualAccessibility`) once per process
    /// so web-based macOS apps expose individual DOM elements instead of just the top-level window.
    private func ensureElectronAccessibilityEnabled(pid: pid_t) {
        let needsWake = awakenedPIDs.withLock { set -> Bool in
            if set.contains(pid) { return false }
            set.insert(pid)
            return true
        }
        guard needsWake else { return }

        let appElem = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(appElem, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(appElem, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
    }

    /// Dumps what the element under `axPoint` exposes via the AX text-marker attributes.
    /// Used to verify which apps can yield exact fonts without pixel matching.
    public func textMarkerDiagnostics(atAXPoint axPoint: CGPoint) -> String {
        guard AXIsProcessTrusted() else {
            return "Accessibility permission not granted."
        }

        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            systemWide,
            Float(axPoint.x),
            Float(axPoint.y),
            &hitElement
        ) == .success, let hit = hitElement else {
            return "No AX element at \(axPoint)."
        }

        var pid: pid_t = 0
        if AXUIElementGetPid(hit, &pid) == .success {
            ensureElectronAccessibilityEnabled(pid: pid)
        }

        let element = drillDownToDeepestChild(from: hit, containing: axPoint)
        let frame = copyFrame(of: element) ?? .zero
        let appName = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "pid \(pid)"
        let role = copyStringAttribute(element, kAXRoleAttribute as CFString) ?? "AXUnknown"

        var header = "App: \(appName)\nRole: \(role)\nFrame: \(frame)\n"
        if let direct = extractExactAttributes(from: element, fallbackText: nil).0 {
            header += "AXAttributedStringForRange already yields: \(direct.fontFamily ?? "?")\n"
        } else {
            header += "AXAttributedStringForRange: no font.\n"
        }

        return header + "\n" + AXTextMarkerFontReader.diagnostics(element: element, axFrame: frame)
    }

    /// Recursively drills down into children containing `axPoint` to find the smallest/deepest element.
    private func drillDownToDeepestChild(from root: AXUIElement, containing axPoint: CGPoint) -> AXUIElement {
        var current = root
        for _ in 0..<18 {
            let children = copyChildren(of: current)
            guard !children.isEmpty else { break }

            // Find the smallest-area child whose frame contains axPoint (capped at 120 children per level for 60fps)
            var bestChild: (elem: AXUIElement, area: CGFloat)?
            for child in children.prefix(120) {
                guard let f = copyFrame(of: child), f.width >= 2, f.height >= 2, f.contains(axPoint) else {
                    continue
                }
                let area = f.width * f.height
                if bestChild == nil || area < bestChild!.area {
                    bestChild = (child, area)
                }
            }

            guard let next = bestChild?.elem else { break }
            current = next
        }
        return current
    }

    private func buildBreadcrumb(stack: [AXUIElement], selectedIndex: Int) -> String {
        // Show up to 3 layers ending at the selected layer (outer › parent › current)
        let hi = min(stack.count - 1, selectedIndex + 2)
        var names: [String] = []
        for idx in stride(from: hi, through: selectedIndex, by: -1) {
            let r = copyStringAttribute(stack[idx], kAXRoleAttribute as CFString) ?? "View"
            names.append(friendlyRoleName(role: r, subrole: nil))
        }
        return names.joined(separator: " › ")
    }

    // MARK: - AX Attribute Helpers

    private func copyAttribute(_ element: AXUIElement, _ attribute: CFString) -> AnyObject? {
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, attribute, &value)
        guard status == .success, let unwrapped = value else { return nil }
        return unwrapped
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        guard let obj = copyAttribute(element, attribute) else { return nil }
        if let str = obj as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }

    private func copyParent(of element: AXUIElement) -> AXUIElement? {
        guard let obj = copyAttribute(element, kAXParentAttribute as CFString) else { return nil }
        guard CFGetTypeID(obj) == AXUIElementGetTypeID() else { return nil }
        return (obj as! AXUIElement)
    }

    private func copyChildren(of element: AXUIElement) -> [AXUIElement] {
        guard let arr = copyAttribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private func copyFrame(of element: AXUIElement) -> CGRect? {
        guard let posVal = copyAttribute(element, kAXPositionAttribute as CFString),
              let sizeVal = copyAttribute(element, kAXSizeAttribute as CFString),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        let okPos = AXValueGetValue(posVal as! AXValue, .cgPoint, &origin)
        let okSize = AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        guard okPos && okSize else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func extractTextValue(from element: AXUIElement) -> String? {
        if let str = copyStringAttribute(element, kAXValueAttribute as CFString) {
            return String(str.prefix(120))
        }
        if let str = copyStringAttribute(element, kAXTitleAttribute as CFString) {
            return String(str.prefix(120))
        }
        return nil
    }

    // MARK: - Exact Typography & Color via AXAttributedString / AXFont

    private func extractExactAttributes(
        from element: AXUIElement,
        fallbackText: String?
    ) -> (TypographyInfo?, SurfaceColorInfo?) {
        // 1. Try directly on the hovered element
        let direct = extractExactAttributesSingle(from: element, fallbackText: fallbackText)
        if direct.0 != nil {
            return direct
        }

        // 2. Many native macOS buttons/rows/cells hold their attributed text inside a single AXStaticText child
        let children = copyChildren(of: element)
        if children.count <= 4 {
            for child in children {
                let role = copyStringAttribute(child, kAXRoleAttribute as CFString)
                if role == kAXStaticTextRole || role == kAXTextFieldRole {
                    let childText = extractTextValue(from: child) ?? fallbackText
                    let childResult = extractExactAttributesSingle(from: child, fallbackText: childText)
                    if childResult.0 != nil {
                        return (childResult.0, direct.1 ?? childResult.1)
                    }
                }
            }
        }

        return direct
    }

    private func extractExactAttributesSingle(
        from element: AXUIElement,
        fallbackText: String?
    ) -> (TypographyInfo?, SurfaceColorInfo?) {
        // Check direct AXFont dictionary attribute first (supported by some AppKit controls)
        if let fontDict = copyAttribute(element, "AXFont" as CFString) as? [String: Any],
           let typo = typographyFromAXFontDict(fontDict, text: fallbackText ?? "") {
            return (typo, nil)
        }

        // Check character count for AXAttributedStringForRange
        let numCharsObj = copyAttribute(element, kAXNumberOfCharactersAttribute as CFString)
        let charCount = (numCharsObj as? NSNumber)?.intValue ?? fallbackText?.count ?? 0
        guard charCount > 0 else { return (nil, nil) }

        var cfRange = CFRange(location: 0, length: min(charCount, 64))
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else {
            return (nil, nil)
        }

        var rawAttrStr: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXAttributedStringForRangeParameterizedAttribute as CFString,
            rangeVal,
            &rawAttrStr
        )

        guard status == .success, let attrStr = rawAttrStr as? NSAttributedString, attrStr.length > 0 else {
            return (nil, nil)
        }

        let attrs = attrStr.attributes(at: 0, effectiveRange: nil)

        var typography: TypographyInfo?
        var fgColor: RGBAColor?
        var bgColor: RGBAColor?

        // AXAttributedString may store font under NSAttributedString.Key.font or "AXFont" dict
        if let nsFont = attrs[.font] as? NSFont {
            typography = typographyFromNSFont(nsFont, text: attrStr.string)
        } else if let axFontDict = attrs[NSAttributedString.Key("AXFont")] as? [String: Any] {
            typography = typographyFromAXFontDict(axFontDict, text: attrStr.string)
        }

        if let nsFg = attrs[.foregroundColor] as? NSColor {
            fgColor = rgbaColor(from: nsFg)
        } else if let cgFg = attrs[NSAttributedString.Key("AXForegroundColor")],
                  CFGetTypeID(cgFg as CFTypeRef) == CGColor.typeID {
            fgColor = rgbaColor(from: cgFg as! CGColor)
        }

        if let nsBg = attrs[.backgroundColor] as? NSColor {
            bgColor = rgbaColor(from: nsBg)
        } else if let cgBg = attrs[NSAttributedString.Key("AXBackgroundColor")],
                  CFGetTypeID(cgBg as CFTypeRef) == CGColor.typeID {
            bgColor = rgbaColor(from: cgBg as! CGColor)
        }

        let surface: SurfaceColorInfo? = (fgColor != nil || bgColor != nil)
            ? SurfaceColorInfo(background: bgColor, foreground: fgColor)
            : nil

        return (typography, surface)
    }

    private func typographyFromNSFont(_ font: NSFont, text: String) -> TypographyInfo {
        let traits = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any]
        let numericWeight = (traits?[.weight] as? NSNumber)?.doubleValue ?? 0.0
        let symbolic = font.fontDescriptor.symbolicTraits
        let weightClass: FontWeightClass
        if symbolic.contains(.bold) && numericWeight <= 0.1 {
            weightClass = .bold
        } else {
            weightClass = FontWeightClass.fromNumericWeight(numericWeight)
        }

        // The PostScript name tells SF Mono and New York apart; the family name may not.
        let family = Self.displayFamily(
            forSystemName: font.fontName.hasPrefix(".") ? font.fontName : (font.familyName ?? font.fontName)
        )
        let lineHeight = ceil(font.ascender - font.descender + font.leading)

        return TypographyInfo(
            textSample: String(text.prefix(80)),
            fontFamily: family,
            postScriptName: font.fontName,
            sizePt: (Double(font.pointSize) * 10.0).rounded() / 10.0,
            weight: weightClass,
            lineHeightPt: Double(lineHeight),
            isItalic: symbolic.contains(.italic),
            isMonospace: symbolic.contains(.monoSpace),
            confidence: .exact,
            topMatches: [FontMatchCandidate(familyName: family, postScriptName: font.fontName, similarity: 1.0)]
        )
    }

    /// Converts a text-marker reading (Chromium/WebKit web content) into exact typography.
    private func typographyFromMarkerReading(
        _ reading: AXTextMarkerFontReader.Reading,
        fallbackText: String?
    ) -> TypographyInfo? {
        let text = reading.textSample ?? fallbackText ?? ""

        // When the PostScript name resolved to a real local font, that path already derives
        // weight/traits/line height correctly.
        if let font = reading.resolvedFont {
            return typographyFromNSFont(font, text: text)
        }

        guard let rawFamily = reading.fontFamily ?? reading.postScriptName else {
            // Chromium: exact size, no family. Keep the size and leave the family open.
            guard let size = reading.sizePt else { return nil }
            return TypographyInfo(
                textSample: String(text.prefix(80)),
                sizePt: size,
                weight: reading.isBold ? .bold : nil,
                isItalic: reading.isItalic,
                confidence: .estimated(0),
                sizeIsExact: true
            )
        }
        let family = Self.displayFamily(forSystemName: rawFamily)

        // No local font file: infer weight from the PostScript name's style suffix, then the
        // explicit bold flag, so "Inter-SemiBold" doesn't collapse to plain bold.
        let weight = reading.postScriptName.flatMap(FontWeightClass.fromStyleName)
            ?? (reading.isBold ? .bold : nil)

        return TypographyInfo(
            textSample: String(text.prefix(80)),
            fontFamily: family,
            postScriptName: reading.postScriptName,
            sizePt: reading.sizePt,
            weight: weight,
            lineHeightPt: nil,
            isItalic: reading.isItalic,
            isMonospace: isMonospaceName(rawFamily),
            confidence: .exact,
            topMatches: reading.postScriptName.map {
                [FontMatchCandidate(familyName: family, postScriptName: $0, similarity: 1.0)]
            } ?? []
        )
    }

    private func isMonospaceName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("mono") || lower.contains("menlo") || lower.contains("monaco") ||
               lower.contains("courier") || lower.contains("consolas")
    }

    private func typographyFromAXFontDict(_ dict: [String: Any], text: String) -> TypographyInfo? {
        let psName = dict["AXFontName"] as? String
        let familyRaw = (dict["AXFontFamily"] as? String) ?? psName
        let size = (dict["AXFontSize"] as? NSNumber)?.doubleValue
        // Chromium containers answer with a size and no name. That is not "the system font".
        guard let familyRaw else { return nil }

        let font = psName.flatMap { NSFont(name: $0, size: size ?? 13.0) }
        if let font {
            return typographyFromNSFont(font, text: text)
        }

        let family = Self.displayFamily(forSystemName: familyRaw)
        return TypographyInfo(
            textSample: String(text.prefix(80)),
            fontFamily: family,
            postScriptName: psName,
            sizePt: size,
            weight: nil,
            lineHeightPt: nil,
            confidence: .exact,
            topMatches: psName.map { [FontMatchCandidate(familyName: family, postScriptName: $0, similarity: 1.0)] } ?? []
        )
    }

    /// Turns the private names of the system fonts (".SFNS-Regular") into the names people use.
    static func displayFamily(forSystemName raw: String) -> String {
        if raw == "SF Pro Text" || raw == "SF Pro Display" { return "SF Pro" }
        guard raw.hasPrefix(".") else { return raw }
        let name = raw.lowercased()
        if name.contains("mono") { return "SF Mono" }
        if name.contains("rounded") { return "SF Pro Rounded" }
        if name.contains("newyork") || name.contains("new york") || name.contains("serif") { return "New York" }
        if name.hasPrefix(".applesystemuifont") || name.hasPrefix(".sf") { return "SF Pro" }
        return raw
    }

    private func rgbaColor(from nsColor: NSColor) -> RGBAColor? {
        guard let srgb = nsColor.usingColorSpace(.sRGB) else { return nil }
        return RGBAColor(
            r: Double(srgb.redComponent),
            g: Double(srgb.greenComponent),
            b: Double(srgb.blueComponent),
            a: Double(srgb.alphaComponent)
        )
    }

    private func rgbaColor(from cgColor: CGColor) -> RGBAColor? {
        guard let nsColor = NSColor(cgColor: cgColor) else { return nil }
        return rgbaColor(from: nsColor)
    }

    // MARK: - Spacing & Sibling Guides

    private func computeSpacing(for element: AXUIElement, frame: CGRect) -> SpacingInfo? {
        guard let parent = copyParent(of: element) else { return nil }
        let parentFrame = copyFrame(of: parent)

        var insets: EdgeInsetsPt?
        var guides: [SpacingGuide] = []

        if let pf = parentFrame, pf.width > frame.width || pf.height > frame.height {
            let top = max(0, frame.minY - pf.minY)
            let bottom = max(0, pf.maxY - frame.maxY)
            let left = max(0, frame.minX - pf.minX)
            let right = max(0, pf.maxX - frame.maxX)
            insets = EdgeInsetsPt(top: top, right: right, bottom: bottom, left: left)
        }

        // Find nearest visible siblings in the 4 cardinal directions (capped at 40 children for 60fps speed)
        let children = copyChildren(of: parent).prefix(40)
        var nearestLeft: (dist: Double, rect: CGRect)?
        var nearestRight: (dist: Double, rect: CGRect)?
        var nearestTop: (dist: Double, rect: CGRect)?
        var nearestBottom: (dist: Double, rect: CGRect)?

        for child in children {
            guard let cf = copyFrame(of: child), cf.width >= 2, cf.height >= 2 else { continue }
            if abs(cf.minX - frame.minX) < 1 && abs(cf.minY - frame.minY) < 1 &&
               abs(cf.width - frame.width) < 1 && abs(cf.height - frame.height) < 1 {
                continue
            }

            let yOverlap = min(frame.maxY, cf.maxY) - max(frame.minY, cf.minY)
            let xOverlap = min(frame.maxX, cf.maxX) - max(frame.minX, cf.minX)

            if yOverlap > 2 {
                if cf.maxX <= frame.minX + 0.5 {
                    let d = Double(frame.minX - cf.maxX)
                    if d >= 1 && (nearestLeft == nil || d < nearestLeft!.dist) {
                        nearestLeft = (d, cf)
                    }
                } else if cf.minX >= frame.maxX - 0.5 {
                    let d = Double(cf.minX - frame.maxX)
                    if d >= 1 && (nearestRight == nil || d < nearestRight!.dist) {
                        nearestRight = (d, cf)
                    }
                }
            }

            if xOverlap > 2 {
                if cf.maxY <= frame.minY + 0.5 {
                    let d = Double(frame.minY - cf.maxY)
                    if d >= 1 && (nearestTop == nil || d < nearestTop!.dist) {
                        nearestTop = (d, cf)
                    }
                } else if cf.minY >= frame.maxY - 0.5 {
                    let d = Double(cf.minY - frame.maxY)
                    if d >= 1 && (nearestBottom == nil || d < nearestBottom!.dist) {
                        nearestBottom = (d, cf)
                    }
                }
            }
        }

        // Build clean redline guides: prefer nearest sibling in each direction, fallback to parent edge
        if let nl = nearestLeft {
            let y = (max(frame.minY, nl.rect.minY) + min(frame.maxY, nl.rect.maxY)) * 0.5
            guides.append(SpacingGuide(
                id: "sib-left",
                start: CGPoint(x: nl.rect.maxX, y: y),
                end: CGPoint(x: frame.minX, y: y),
                distancePt: nl.dist,
                axis: .horizontal
            ))
        } else if let pf = parentFrame, frame.minX - pf.minX >= 1 {
            guides.append(SpacingGuide(
                id: "par-left",
                start: CGPoint(x: pf.minX, y: frame.midY),
                end: CGPoint(x: frame.minX, y: frame.midY),
                distancePt: frame.minX - pf.minX,
                axis: .horizontal
            ))
        }

        if let nr = nearestRight {
            let y = (max(frame.minY, nr.rect.minY) + min(frame.maxY, nr.rect.maxY)) * 0.5
            guides.append(SpacingGuide(
                id: "sib-right",
                start: CGPoint(x: frame.maxX, y: y),
                end: CGPoint(x: nr.rect.minX, y: y),
                distancePt: nr.dist,
                axis: .horizontal
            ))
        } else if let pf = parentFrame, pf.maxX - frame.maxX >= 1 {
            guides.append(SpacingGuide(
                id: "par-right",
                start: CGPoint(x: frame.maxX, y: frame.midY),
                end: CGPoint(x: pf.maxX, y: frame.midY),
                distancePt: pf.maxX - frame.maxX,
                axis: .horizontal
            ))
        }

        if let nt = nearestTop {
            let x = (max(frame.minX, nt.rect.minX) + min(frame.maxX, nt.rect.maxX)) * 0.5
            guides.append(SpacingGuide(
                id: "sib-top",
                start: CGPoint(x: x, y: nt.rect.maxY),
                end: CGPoint(x: x, y: frame.minY),
                distancePt: nt.dist,
                axis: .vertical
            ))
        } else if let pf = parentFrame, frame.minY - pf.minY >= 1 {
            guides.append(SpacingGuide(
                id: "par-top",
                start: CGPoint(x: frame.midX, y: pf.minY),
                end: CGPoint(x: frame.midX, y: frame.minY),
                distancePt: frame.minY - pf.minY,
                axis: .vertical
            ))
        }

        if let nb = nearestBottom {
            let x = (max(frame.minX, nb.rect.minX) + min(frame.maxX, nb.rect.maxX)) * 0.5
            guides.append(SpacingGuide(
                id: "sib-bottom",
                start: CGPoint(x: x, y: frame.maxY),
                end: CGPoint(x: x, y: nb.rect.minY),
                distancePt: nb.dist,
                axis: .vertical
            ))
        } else if let pf = parentFrame, pf.maxY - frame.maxY >= 1 {
            guides.append(SpacingGuide(
                id: "par-bottom",
                start: CGPoint(x: frame.midX, y: frame.maxY),
                end: CGPoint(x: frame.midX, y: pf.maxY),
                distancePt: pf.maxY - frame.maxY,
                axis: .vertical
            ))
        }

        return SpacingInfo(parentFrame: parentFrame, parentInsets: insets, guides: guides)
    }

    private func friendlyRoleName(role: String, subrole: String?) -> String {
        let map: [String: String] = [
            "AXButton": "Button",
            "AXStaticText": "Text",
            "AXTextField": "Text Field",
            "AXTextArea": "Text Area",
            "AXGroup": "Container",
            "AXWindow": "Window",
            "AXToolbar": "Toolbar",
            "AXImage": "Image",
            "AXCheckBox": "Checkbox",
            "AXRadioButton": "Radio",
            "AXPopUpButton": "Dropdown",
            "AXLink": "Link",
            "AXHeading": "Heading",
            "AXRow": "Row",
            "AXCell": "Cell",
            "AXScrollArea": "Scroll Area",
            "AXTabGroup": "Tabs",
            "AXMenuItem": "Menu Item",
            "AXWebArea": "Web Area"
        ]
        if let mapped = map[role] { return mapped }
        if role.hasPrefix("AX") {
            return String(role.dropFirst(2))
        }
        return subrole ?? role
    }
}
