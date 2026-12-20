import Foundation
import CoreGraphics

// MARK: - Preferences & Units

public enum MeasurementUnit: String, CaseIterable, Sendable, Codable, Identifiable {
    case pt
    case px

    public var id: String { rawValue }
    public var label: String { rawValue }

    public func format(_ points: Double, scale: Double = 2.0) -> String {
        let value = (self == .pt) ? points : points * scale
        if abs(value - value.rounded()) < 0.05 {
            return "\(Int(value.rounded()))\(rawValue)"
        }
        return String(format: "%.1f%@", value, rawValue)
    }
}

public enum ColorFormat: String, CaseIterable, Sendable, Codable, Identifiable {
    case hex = "HEX"
    case rgb = "RGB"
    case hsl = "HSL"

    public var id: String { rawValue }
}

// MARK: - Confidence & Provenance

public enum MeasurementConfidence: Sendable, Equatable, Hashable {
    case exact
    case estimated(Double) // 0.0 ... 1.0

    public var badgeText: String {
        switch self {
        case .exact:
            return "Exact"
        case .estimated(let score):
            let pct = Int((min(max(score, 0), 1) * 100).rounded())
            return "~\(pct)%"
        }
    }

    public var isExact: Bool {
        if case .exact = self { return true }
        return false
    }
}

public enum InspectionSource: String, Sendable, Equatable {
    case accessibility = "AX"
    case accessibilityWithPixels = "AX + Pixels"
    case screenshotVision = "Vision"
    case manualSelection = "Selection"
}

// MARK: - Color Models

public struct RGBAColor: Sendable, Equatable, Hashable {
    public let r: Double // 0...1
    public let g: Double // 0...1
    public let b: Double // 0...1
    public let a: Double // 0...1

    public init(r: Double, g: Double, b: Double, a: Double = 1.0) {
        self.r = min(max(r, 0), 1)
        self.g = min(max(g, 0), 1)
        self.b = min(max(b, 0), 1)
        self.a = min(max(a, 0), 1)
    }

    public init(r8: UInt8, g8: UInt8, b8: UInt8, a8: UInt8 = 255) {
        self.init(
            r: Double(r8) / 255.0,
            g: Double(g8) / 255.0,
            b: Double(b8) / 255.0,
            a: Double(a8) / 255.0
        )
    }

    public var r8: Int { Int((r * 255.0).rounded()) }
    public var g8: Int { Int((g * 255.0).rounded()) }
    public var b8: Int { Int((b * 255.0).rounded()) }
    public var a8: Int { Int((a * 255.0).rounded()) }

    public var hexString: String {
        if a8 < 255 {
            return String(format: "#%02X%02X%02X%02X", r8, g8, b8, a8)
        }
        return String(format: "#%02X%02X%02X", r8, g8, b8)
    }

    public var rgbString: String {
        if a8 < 255 {
            return String(format: "rgba(%d, %d, %d, %.2f)", r8, g8, b8, a)
        }
        return "rgb(\(r8), \(g8), \(b8))"
    }

    public var hslComponents: (h: Int, s: Int, l: Int) {
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let l = (maxC + minC) / 2.0

        var h: Double = 0
        var s: Double = 0
        if delta > 0.0001 {
            s = l > 0.5 ? delta / (2.0 - maxC - minC) : delta / (maxC + minC)
            if maxC == r {
                h = ((g - b) / delta) + (g < b ? 6.0 : 0.0)
            } else if maxC == g {
                h = ((b - r) / delta) + 2.0
            } else {
                h = ((r - g) / delta) + 4.0
            }
            h *= 60.0
        }
        return (Int(h.rounded()) % 360, Int((s * 100.0).rounded()), Int((l * 100.0).rounded()))
    }

    public var hslString: String {
        let (h, s, l) = hslComponents
        if a8 < 255 {
            return String(format: "hsla(%d, %d%%, %d%%, %.2f)", h, s, l, a)
        }
        return "hsl(\(h), \(s)%, \(l)%)"
    }

    public func formatted(as format: ColorFormat) -> String {
        switch format {
        case .hex: return hexString
        case .rgb: return rgbString
        case .hsl: return hslString
        }
    }

    /// Relative luminance per WCAG 2.1
    public var relativeLuminance: Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? (c / 12.92) : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// WCAG 2.1 contrast ratio against another color (1.0 ... 21.0)
    public func contrastRatio(with other: RGBAColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    /// Squared perceptual-weighted RGB distance (0...~3)
    public func perceptualDistanceSquared(to other: RGBAColor) -> Double {
        let rMean = (r + other.r) * 0.5
        let dr = r - other.r
        let dg = g - other.g
        let db = b - other.b
        return (2.0 + rMean) * dr * dr + 4.0 * dg * dg + (3.0 - rMean) * db * db
    }
}

public enum ContrastGrade: String, Sendable, Equatable {
    case aaa = "AAA"
    case aa = "AA"
    case aaLarge = "AA Large"
    case fail = "Fail"

    public static func grade(for ratio: Double) -> ContrastGrade {
        if ratio >= 7.0 { return .aaa }
        if ratio >= 4.5 { return .aa }
        if ratio >= 3.0 { return .aaLarge }
        return .fail
    }
}

public struct BorderInfo: Sendable, Equatable {
    public let color: RGBAColor
    public let widthPt: Double
    public let confidence: MeasurementConfidence

    public init(color: RGBAColor, widthPt: Double, confidence: MeasurementConfidence) {
        self.color = color
        self.widthPt = widthPt
        self.confidence = confidence
    }
}

public struct SurfaceColorInfo: Sendable, Equatable {
    public let background: RGBAColor?
    public let foreground: RGBAColor?
    public let border: BorderInfo?
    public let cornerRadiusPt: Double?
    public let cornerRadiusConfidence: MeasurementConfidence?
    public let contrastRatio: Double?
    public let contrastGrade: ContrastGrade?

    public init(
        background: RGBAColor? = nil,
        foreground: RGBAColor? = nil,
        border: BorderInfo? = nil,
        cornerRadiusPt: Double? = nil,
        cornerRadiusConfidence: MeasurementConfidence? = nil
    ) {
        self.background = background
        self.foreground = foreground
        self.border = border
        self.cornerRadiusPt = cornerRadiusPt
        self.cornerRadiusConfidence = cornerRadiusConfidence
        if let bg = background, let fg = foreground {
            let ratio = fg.contrastRatio(with: bg)
            self.contrastRatio = ratio
            self.contrastGrade = ContrastGrade.grade(for: ratio)
        } else {
            self.contrastRatio = nil
            self.contrastGrade = nil
        }
    }
}

// MARK: - Typography Models

public enum FontWeightClass: Int, Sendable, CaseIterable, Comparable {
    case ultraLight = 100
    case thin = 200
    case light = 300
    case regular = 400
    case medium = 500
    case semibold = 600
    case bold = 700
    case heavy = 800
    case black = 900

    public static func < (lhs: FontWeightClass, rhs: FontWeightClass) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var displayName: String {
        switch self {
        case .ultraLight: return "UltraLight"
        case .thin: return "Thin"
        case .light: return "Light"
        case .regular: return "Regular"
        case .medium: return "Medium"
        case .semibold: return "Semibold"
        case .bold: return "Bold"
        case .heavy: return "Heavy"
        case .black: return "Black"
        }
    }

    public var labelWithWeight: String {
        "\(displayName) (\(rawValue))"
    }

    public static func fromNumericWeight(_ numeric: Double) -> FontWeightClass {
        // NSFont.Weight ranges roughly -0.8 (ultraLight) to +0.62 (black), 0.0 = regular
        switch numeric {
        case ..<(-0.65): return .ultraLight
        case ..<(-0.45): return .thin
        case ..<(-0.18): return .light
        case ..<0.12: return .regular
        case ..<0.27: return .medium
        case ..<0.35: return .semibold
        case ..<0.48: return .bold
        case ..<0.58: return .heavy
        default: return .black
        }
    }

    public static func fromStrokeRatio(_ strokeToCapRatio: Double) -> FontWeightClass {
        // Empirical stroke-width / cap-height ratios for Latin glyphs
        switch strokeToCapRatio {
        case ..<0.075: return .thin
        case ..<0.105: return .light
        case ..<0.145: return .regular
        case ..<0.180: return .medium
        case ..<0.215: return .semibold
        case ..<0.265: return .bold
        default: return .heavy
        }
    }
}

public struct FontMatchCandidate: Sendable, Equatable, Identifiable {
    public let id: String
    public let familyName: String
    public let postScriptName: String
    public let similarity: Double // 0...1
    /// Non-nil when this font was directly found bundled inside the inspected app's `.app` files.
    public let bundledInApp: String?
    /// Exact `.ttf`/`.otf` filename inside the app bundle if discovered directly from disk.
    public let fontFileName: String?

    public init(
        familyName: String,
        postScriptName: String,
        similarity: Double,
        bundledInApp: String? = nil,
        fontFileName: String? = nil
    ) {
        self.id = postScriptName
        self.familyName = familyName
        self.postScriptName = postScriptName
        self.similarity = min(max(similarity, 0), 1)
        self.bundledInApp = bundledInApp
        self.fontFileName = fontFileName
    }

    public var percentageText: String {
        "\(Int((similarity * 100).rounded()))%"
    }
}

public struct TypographyInfo: Sendable, Equatable {
    public let textSample: String?
    public let fontFamily: String?
    public let postScriptName: String?
    public let sizePt: Double?
    public let weight: FontWeightClass?
    public let lineHeightPt: Double?
    public let isItalic: Bool
    public let isMonospace: Bool
    public let confidence: MeasurementConfidence
    public let topMatches: [FontMatchCandidate]
    /// All custom font families discovered directly inside the inspected app's bundle.
    public let appBundledFamilies: [String]
    /// Letter-spacing in em. Negative means tight tracking. `nil` when unknown.
    public let letterSpacingEm: Double?
    /// The size came from the app itself, even if the family had to be matched from pixels.
    public let sizeIsExact: Bool

    public init(
        textSample: String? = nil,
        fontFamily: String? = nil,
        postScriptName: String? = nil,
        sizePt: Double? = nil,
        weight: FontWeightClass? = nil,
        lineHeightPt: Double? = nil,
        isItalic: Bool = false,
        isMonospace: Bool = false,
        confidence: MeasurementConfidence = .estimated(0.5),
        topMatches: [FontMatchCandidate] = [],
        appBundledFamilies: [String] = [],
        letterSpacingEm: Double? = nil,
        sizeIsExact: Bool = false
    ) {
        self.textSample = textSample
        self.fontFamily = fontFamily
        self.postScriptName = postScriptName
        self.sizePt = sizePt
        self.weight = weight
        self.lineHeightPt = lineHeightPt
        self.isItalic = isItalic
        self.isMonospace = isMonospace
        self.confidence = confidence
        self.topMatches = topMatches
        self.appBundledFamilies = appBundledFamilies
        self.letterSpacingEm = letterSpacingEm
        self.sizeIsExact = sizeIsExact || confidence.isExact
    }

    /// Formatted letter-spacing for display, omitted when negligible.
    public var letterSpacingText: String? {
        guard let letterSpacingEm, abs(letterSpacingEm) >= 0.004 else { return nil }
        return String(format: "%+.3fem", letterSpacingEm)
    }
}

// MARK: - Spacing & Redline Models

public enum GuideAxis: String, Sendable, Equatable {
    case horizontal
    case vertical
}

public struct SpacingGuide: Sendable, Equatable, Identifiable {
    public let id: String
    public let start: CGPoint
    public let end: CGPoint
    public let distancePt: Double
    public let axis: GuideAxis
    public let label: String?

    public init(
        id: String = UUID().uuidString,
        start: CGPoint,
        end: CGPoint,
        distancePt: Double,
        axis: GuideAxis,
        label: String? = nil
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.distancePt = distancePt
        self.axis = axis
        self.label = label
    }

    public var midpoint: CGPoint {
        CGPoint(x: (start.x + end.x) / 2.0, y: (start.y + end.y) / 2.0)
    }
}

public struct EdgeInsetsPt: Sendable, Equatable {
    public let top: Double
    public let right: Double
    public let bottom: Double
    public let left: Double

    public init(top: Double, right: Double, bottom: Double, left: Double) {
        self.top = top
        self.right = right
        self.bottom = bottom
        self.left = left
    }
}

public struct SpacingInfo: Sendable, Equatable {
    public let parentFrame: CGRect?
    public let parentInsets: EdgeInsetsPt?
    public let guides: [SpacingGuide]

    public init(
        parentFrame: CGRect? = nil,
        parentInsets: EdgeInsetsPt? = nil,
        guides: [SpacingGuide] = []
    ) {
        self.parentFrame = parentFrame
        self.parentInsets = parentInsets
        self.guides = guides
    }

    /// Computes Figma-style spacing guides from a target rect to a container or reference rect.
    /// Coordinates are top-left origin (standard screen / image coordinates).
    public static func guidesBetween(source: CGRect, target: CGRect) -> [SpacingGuide] {
        var result: [SpacingGuide] = []

        // If target encloses source (container padding)
        if target.contains(source) || target.insetBy(dx: -1, dy: -1).contains(source) {
            let top = max(0, source.minY - target.minY)
            let bottom = max(0, target.maxY - source.maxY)
            let left = max(0, source.minX - target.minX)
            let right = max(0, target.maxX - source.maxX)

            let midX = source.midX
            let midY = source.midY

            if top >= 1 {
                result.append(SpacingGuide(
                    id: "pad-top",
                    start: CGPoint(x: midX, y: target.minY),
                    end: CGPoint(x: midX, y: source.minY),
                    distancePt: top,
                    axis: .vertical,
                    label: "top"
                ))
            }
            if bottom >= 1 {
                result.append(SpacingGuide(
                    id: "pad-bottom",
                    start: CGPoint(x: midX, y: source.maxY),
                    end: CGPoint(x: midX, y: target.maxY),
                    distancePt: bottom,
                    axis: .vertical,
                    label: "bottom"
                ))
            }
            if left >= 1 {
                result.append(SpacingGuide(
                    id: "pad-left",
                    start: CGPoint(x: target.minX, y: midY),
                    end: CGPoint(x: source.minX, y: midY),
                    distancePt: left,
                    axis: .horizontal,
                    label: "left"
                ))
            }
            if right >= 1 {
                result.append(SpacingGuide(
                    id: "pad-right",
                    start: CGPoint(x: source.maxX, y: midY),
                    end: CGPoint(x: target.maxX, y: midY),
                    distancePt: right,
                    axis: .horizontal,
                    label: "right"
                ))
            }
            return result
        }

        // Otherwise compute horizontal / vertical gaps between two disjoint or partially overlapping elements
        let midY = overlapMid(source.minY, source.maxY, target.minY, target.maxY) ?? source.midY
        let midX = overlapMid(source.minX, source.maxX, target.minX, target.maxX) ?? source.midX

        if target.minX >= source.maxX {
            let gap = target.minX - source.maxX
            if gap >= 0.5 {
                result.append(SpacingGuide(
                    id: "gap-right",
                    start: CGPoint(x: source.maxX, y: midY),
                    end: CGPoint(x: target.minX, y: midY),
                    distancePt: gap,
                    axis: .horizontal
                ))
            }
        } else if source.minX >= target.maxX {
            let gap = source.minX - target.maxX
            if gap >= 0.5 {
                result.append(SpacingGuide(
                    id: "gap-left",
                    start: CGPoint(x: target.maxX, y: midY),
                    end: CGPoint(x: source.minX, y: midY),
                    distancePt: gap,
                    axis: .horizontal
                ))
            }
        }

        if target.minY >= source.maxY {
            let gap = target.minY - source.maxY
            if gap >= 0.5 {
                result.append(SpacingGuide(
                    id: "gap-bottom",
                    start: CGPoint(x: midX, y: source.maxY),
                    end: CGPoint(x: midX, y: target.minY),
                    distancePt: gap,
                    axis: .vertical
                ))
            }
        } else if source.minY >= target.maxY {
            let gap = source.minY - target.maxY
            if gap >= 0.5 {
                result.append(SpacingGuide(
                    id: "gap-top",
                    start: CGPoint(x: midX, y: target.maxY),
                    end: CGPoint(x: midX, y: source.minY),
                    distancePt: gap,
                    axis: .vertical
                ))
            }
        }

        return result
    }

    private static func overlapMid(_ a0: CGFloat, _ a1: CGFloat, _ b0: CGFloat, _ b1: CGFloat) -> CGFloat? {
        let lo = max(a0, b0)
        let hi = min(a1, b1)
        guard hi > lo else { return nil }
        return (lo + hi) * 0.5
    }
}

// MARK: - Inspected Element

public struct InspectedElement: Sendable, Equatable, Identifiable {
    public let id: String
    /// Frame in logical points (top-left origin: screen space for live mode, image point space for screenshot mode)
    public let frame: CGRect
    public let scaleFactor: Double
    public let role: String
    public let roleDescription: String
    public let appName: String?
    /// The app that owns a live element. `nil` for screenshots.
    public let processID: Int32?
    public let title: String?
    public let textValue: String?
    public let source: InspectionSource
    public let typography: TypographyInfo?
    public let surface: SurfaceColorInfo?
    public let spacing: SpacingInfo?
    public let hierarchyDepth: Int
    public let layerCount: Int
    public let layerBreadcrumb: String?

    public init(
        id: String = UUID().uuidString,
        frame: CGRect,
        scaleFactor: Double = 2.0,
        role: String,
        roleDescription: String,
        appName: String? = nil,
        processID: Int32? = nil,
        title: String? = nil,
        textValue: String? = nil,
        source: InspectionSource,
        typography: TypographyInfo? = nil,
        surface: SurfaceColorInfo? = nil,
        spacing: SpacingInfo? = nil,
        hierarchyDepth: Int = 0,
        layerCount: Int = 1,
        layerBreadcrumb: String? = nil
    ) {
        self.id = id
        self.frame = frame
        self.scaleFactor = scaleFactor
        self.role = role
        self.roleDescription = roleDescription
        self.appName = appName
        self.processID = processID
        self.title = title
        self.textValue = textValue
        self.source = source
        self.typography = typography
        self.surface = surface
        self.spacing = spacing
        self.hierarchyDepth = hierarchyDepth
        self.layerCount = max(1, layerCount)
        self.layerBreadcrumb = layerBreadcrumb
    }

    public func withUpdated(
        typography: TypographyInfo?? = nil,
        surface: SurfaceColorInfo?? = nil,
        spacing: SpacingInfo?? = nil,
        source: InspectionSource? = nil
    ) -> InspectedElement {
        InspectedElement(
            id: id,
            frame: frame,
            scaleFactor: scaleFactor,
            role: role,
            roleDescription: roleDescription,
            appName: appName,
            processID: processID,
            title: title,
            textValue: textValue,
            source: source ?? self.source,
            typography: typography ?? self.typography,
            surface: surface ?? self.surface,
            spacing: spacing ?? self.spacing,
            hierarchyDepth: hierarchyDepth,
            layerCount: layerCount,
            layerBreadcrumb: layerBreadcrumb
        )
    }

    public var displayName: String {
        if let title, !title.isEmpty {
            return "\(roleDescription) · \"\(title.prefix(28))\""
        }
        if let textValue, !textValue.isEmpty {
            return "\(roleDescription) · \"\(textValue.prefix(28))\""
        }
        return roleDescription
    }
}
