import Foundation
import AppKit
import CoreText
import os

/// An opened font and the sizes of it already in use. Opening a font takes a process-wide lock, and
/// CoreText measures the whole alphabet again for each new one, which dominates when thousands of
/// candidates are drawn at once.
final class LoadedFont: Sendable, Hashable {
    /// `CTFont` is immutable, and documented as safe to share between threads.
    private struct Shared: @unchecked Sendable { let font: CTFont }

    /// Whether a line laid out at one size is the same line at every size, only larger. Not so for
    /// fonts that adjust their shapes (`opsz`) or spacing (`trak`) to the size.
    let scalesLinearly: Bool
    private let open: @Sendable (Double) -> CTFont
    private let sizes = OSAllocatedUnfairLock<[Double: Shared]>(initialState: [:])
    private static let referenceSize = 14.0
    /// Half-point steps over the usual text sizes. Bounds memory; screens reuse far fewer.
    private static let maximumSizes = 32

    /// An installed font.
    init(_ font: CTFont) {
        let opticalSize = 0x6F70737A // 'opsz'
        let axes = CTFontCopyVariationAxes(font) as? [[CFString: Any]] ?? []
        scalesLinearly = CTFontCopyTable(font, CTFontTableTag(kCTFontTableTrak), []) == nil
            && !axes.contains { ($0[kCTFontVariationAxisIdentifierKey] as? Int) == opticalSize }
        let shared = Shared(font: font)
        open = { @Sendable size in CTFontCreateCopyWithAttributes(shared.font, size, nil, nil) }
    }

    /// A system font, which must be requested at its real size to get the shapes apps draw.
    init(system open: @escaping @Sendable (Double) -> CTFont) {
        scalesLinearly = false
        self.open = open
    }

    /// A font to lay text out in, and how much to enlarge the result to get `size`.
    func layout(size: Double) -> (font: CTFont, scale: Double) {
        scalesLinearly ? (font(size: Self.referenceSize), size / Self.referenceSize) : (font(size: size), 1)
    }

    private func font(size: Double) -> CTFont {
        if let known = sizes.withLock({ $0[size] }) { return known.font }
        let opened = Shared(font: open(size))
        sizes.withLock {
            if $0.count >= Self.maximumSizes { $0.removeAll() }
            $0[size] = opened
        }
        return opened.font
    }

    static func == (a: LoadedFont, b: LoadedFont) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

/// One concrete, drawable font face (a family plus a specific weight/style), as opposed to a family
/// name with a requested weight that the system may or may not honour.
public struct FontFace: Sendable, Hashable {
    /// Family name as shown to the user ("SF Pro", "Avenir Next").
    public let family: String
    public let postScriptName: String
    public let weight: FontWeightClass
    public let isItalic: Bool
    public let isMonospace: Bool
    /// Ships with macOS. Breaks ties between a system font and an identical third-party clone.
    let isAppleFont: Bool
    let font: LoadedFont

    static func systemFont(size: Double, weight: CGFloat, design: String, italic: Bool) -> NSFont {
        let base = NSFont.systemFont(ofSize: size, weight: NSFont.Weight(weight))
        var descriptor = base.fontDescriptor
        if design != NSFontDescriptor.SystemDesign.default.rawValue,
           let designed = descriptor.withDesign(NSFontDescriptor.SystemDesign(rawValue: design)) {
            descriptor = designed
        }
        if italic { descriptor = descriptor.withSymbolicTraits(.italic) }
        return NSFont(descriptor: descriptor, size: size) ?? base
    }
}

/// Expands font families into their installed faces and caches the result.
final class FontFaceCatalog: @unchecked Sendable {
    static let shared = FontFaceCatalog()

    private let cache = OSAllocatedUnfairLock<[String: [FontFace]]>(initialState: [:])

    func faces(for families: [String]) -> [FontFace] {
        families.flatMap { family -> [FontFace] in
            if let cached = cache.withLock({ $0[family] }) { return cached }
            let loaded = Self.load(family: family)
            cache.withLock { $0[family] = loaded }
            return loaded
        }
    }

    func invalidate() {
        cache.withLock { $0.removeAll() }
    }

    private static func load(family: String) -> [FontFace] {
        if family == ".AppleSystemUIFont" { return systemFaces() }

        var seen = Set<String>()
        return (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap { member in
            guard let name = member.first as? String, seen.insert(name).inserted else { return nil }
            let font = CTFontCreateWithName(name as CFString, 14, nil)
            // CTFontCreateWithName silently substitutes another font for a name it cannot resolve.
            guard CTFontCopyPostScriptName(font) as String == name else { return nil }

            let traits = CTFontCopyTraits(font) as NSDictionary
            let numeric = (traits[kCTFontWeightTrait] as? NSNumber)?.doubleValue ?? 0
            let symbolic = CTFontGetSymbolicTraits(font)
            let style = (member.count > 1 ? member[1] as? String : nil) ?? ""
            let url = CTFontCopyAttribute(font, kCTFontURLAttribute) as? URL
            return FontFace(
                family: family,
                postScriptName: name,
                weight: FontWeightClass.fromStyleName(style) ?? .fromNumericWeight(numeric),
                isItalic: symbolic.contains(.traitItalic),
                isMonospace: symbolic.contains(.traitMonoSpace),
                isAppleFont: url?.path.hasPrefix("/System/") ?? false,
                font: LoadedFont(font)
            )
        }
    }

    /// The system font is hidden from `NSFontManager`, along with its mono, serif and rounded
    /// designs, so its faces are listed explicitly.
    private static func systemFaces() -> [FontFace] {
        let weights: [(NSFont.Weight, FontWeightClass)] = [
            (.ultraLight, .ultraLight), (.thin, .thin), (.light, .light), (.regular, .regular),
            (.medium, .medium), (.semibold, .semibold), (.bold, .bold), (.heavy, .heavy), (.black, .black)
        ]
        let designs: [(NSFontDescriptor.SystemDesign, String)] = [
            (.default, "SF Pro"), (.monospaced, "SF Mono"), (.serif, "New York"), (.rounded, "SF Pro Rounded")
        ]
        var result: [FontFace] = []
        for (design, family) in designs {
            for (weight, weightClass) in weights {
                for italic in [false, true] {
                    if italic && design == .rounded { continue }
                    let font = FontFace.systemFont(
                        size: 14, weight: weight.rawValue, design: design.rawValue, italic: italic
                    )
                    result.append(FontFace(
                        family: family,
                        postScriptName: font.fontName,
                        weight: weightClass,
                        isItalic: italic,
                        isMonospace: design == .monospaced,
                        isAppleFont: true,
                        font: LoadedFont(system: { size in
                            FontFace.systemFont(
                                size: size, weight: weight.rawValue, design: design.rawValue, italic: italic
                            ) as CTFont
                        })
                    ))
                }
            }
        }
        return result
    }
}

extension FontWeightClass {
    /// Maps a style or PostScript name ("SemiBold Italic", "Inter-SemiBold") to a weight class.
    /// Compound names come first so "ExtraBold" is not read as "Bold".
    static func fromStyleName(_ name: String) -> FontWeightClass? {
        let normalized = name.lowercased().filter(\.isLetter)
        let table: [(String, FontWeightClass)] = [
            ("ultralight", .ultraLight), ("extralight", .ultraLight),
            ("semibold", .semibold), ("demibold", .semibold),
            ("extrabold", .heavy), ("ultrabold", .heavy),
            ("extrablack", .black), ("ultrablack", .black),
            ("black", .black), ("heavy", .heavy),
            ("medium", .medium), ("regular", .regular), ("normal", .regular), ("book", .regular),
            ("bold", .bold), ("light", .light), ("thin", .thin), ("hairline", .thin)
        ]
        return table.first { normalized.contains($0.0) }?.1
    }
}
