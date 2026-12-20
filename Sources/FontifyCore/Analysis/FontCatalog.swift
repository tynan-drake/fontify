import Foundation
import AppKit
import CoreText
import os

/// Dynamically discovers all Latin fonts installed on macOS plus custom fonts bundled
/// inside `/Applications/*.app` (e.g. `Ableton Sans` inside Ableton Live) and registers
/// bundled fonts process-locally via `CTFontManager` (never modifying system fonts).
public final class FontCatalog: @unchecked Sendable {
    public static let shared = FontCatalog()

    private struct State {
        var families: [String]
        var familySet: Set<String>
        var scannedAppBundles: Set<String> = []
        var hasScannedApplications: Bool = false
    }

    private let state: OSAllocatedUnfairLock<State>

    private init() {
        let initial = Self.discoverInstalledLatinFamilies()
        self.state = OSAllocatedUnfairLock(initialState: State(
            families: initial,
            familySet: Set(initial)
        ))
        // Kick off a fast background scan of /Applications/*.app font folders so
        // screenshot inspection immediately knows about bundled app fonts like Ableton Sans!
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.scanApplicationsFolder()
            // Load every face up front so the first hover doesn't pay for it.
            guard let self else { return }
            _ = FontFaceCatalog.shared.faces(for: self.candidateFamilies())
        }
    }

    /// Returns all currently indexed Latin & app-bundled candidate font families.
    public func candidateFamilies() -> [String] {
        state.withLock { $0.families }
    }

    /// Synchronously ensures bundled fonts for a specific `.app` bundle (e.g. currently hovered app) are registered.
    @discardableResult
    public func registerFontsForApp(bundleURL: URL) -> AppBundleFontProfile {
        let profile = AppBundleInspector.shared.inspectAppBundle(at: bundleURL)
        let path = bundleURL.path
        let isNewBundle = state.withLock { s in
            let isNew = s.scannedAppBundles.insert(path).inserted
            for fam in profile.bundledFamilies where !s.familySet.contains(fam) {
                s.familySet.insert(fam)
                s.families.append(fam)
            }
            return isNew
        }

        // A newly registered file can add faces to a family that is already cached.
        if !profile.bundledFamilies.isEmpty, isNewBundle { FontFaceCatalog.shared.invalidate() }

        return profile
    }

    /// Scans common font folders inside `/Applications/*.app` and `~/Applications/*.app` once.
    public func scanApplicationsFolder() {
        let shouldScan = state.withLock { s -> Bool in
            if s.hasScannedApplications { return false }
            s.hasScannedApplications = true
            return true
        }
        guard shouldScan else { return }

        let fm = FileManager.default
        let appDirs: [URL] = [
            URL(fileURLWithPath: "/Applications"),
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        ]

        for dir in appDirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for item in items where item.pathExtension.lowercased() == "app" {
                registerFontsForApp(bundleURL: item)
            }
        }
    }

    // MARK: - Installed System & User Latin Fonts

    private static func discoverInstalledLatinFamilies() -> [String] {
        let all = NSFontManager.shared.availableFontFamilies
        var result: [String] = [".AppleSystemUIFont"]
        var seenCanonical: Set<String> = ["SF Pro"]

        // Exclude symbol, emoji, dingbat, and non-Latin-primary system script families
        let excludedSubstrings: [String] = [
            "Emoji", "Braille", "Symbols", "Wingdings", "Webdings", "Dingbats",
            "Hebrew", "Arabic", "Al Bayan", "Al Nile", "Al Tarikh", "Baghdad",
            "Damascus", "Farah", "Geeza", "Kufi", "Misha", "Nadeem", "Sana",
            "Devanagari", "Bangla", "Gujarati", "Gurmukhi", "Kannada", "Khmer",
            "Lao", "Malayalam", "Myanmar", "Oriya", "Sinhala", "Tamil", "Telugu",
            "Thai", "Tibetan", "Ayuthaya", "Krungthep", "Sathu", "Silom", "Thonburi",
            "Hiragino", "PingFang", "Heiti", "Songti", "Kaiti", "Yuanti", "Wawati",
            "AppleGothic", "AppleMyungjo", "Apple SD", "Apple Li", "STSong", "STKaiti",
            "STFangsong", "STHeiti", "BiauKai", "LiHei", "LiSong", "Osaka", "Klee",
            "Tsukushi", "Toppan", "YuMincho", "YuGothic", "YuKyokasho",
            "Noto Sans ", "Noto Serif ", "Kohinoor", "Shree", "ITF ", "Diwan",
            "DecoType", "Waseem", "Raanana", "Corsiva Hebrew", "New Peninim",
            "Mshtakan", "Kefa", "Euphemia", "InaiMathi", "Plantagenet", "Galvji",
            "Mukta", "Mishafi", "BM ", "GungSeo", "HeadLineA", "PCMyungjo", "PilGi",
            "Kailasa", "Kokonor", "Damascus", "LastResort", "GB18030", "CJKSymbols"
        ]

        // Deduplicate optical variants of SF Pro so SF Pro only gets ONE fair entry
        let sfProVariants: Set<String> = ["SF Pro", "SF Pro Text", "SF Pro Display"]

        for family in all {
            if family.hasPrefix(".") { continue }
            if sfProVariants.contains(family) { continue }
            if excludedSubstrings.contains(where: { family.localizedCaseInsensitiveContains($0) }) {
                continue
            }
            if seenCanonical.contains(family) { continue }

            // Verify font actually renders standard ASCII Latin letters
            guard let font = NSFont(name: family, size: 14) ??
                    NSFont(descriptor: NSFontDescriptor(fontAttributes: [.family: family]), size: 14) else {
                continue
            }
            let ctFont = font as CTFont
            var sampleChars: [UniChar] = Array("Aagest".utf16)
            var glyphs = [CGGlyph](repeating: 0, count: sampleChars.count)
            guard CTFontGetGlyphsForCharacters(ctFont, &sampleChars, &glyphs, sampleChars.count),
                  glyphs.allSatisfy({ $0 != 0 }) else {
                continue
            }

            seenCanonical.insert(family)
            result.append(family)
        }

        return result
    }
}
