import Foundation
import AppKit
import CoreText
import os

/// Describes the fonts directly discovered inside a macOS `.app` bundle on disk.
public struct AppBundleFontProfile: Sendable, Equatable {
    public let appName: String
    public let bundlePath: String
    /// Font family names extracted from `.ttf`/`.otf` files inside the app bundle.
    public let bundledFamilies: [String]
    /// Maps family name -> representative font filename (e.g. "Ableton Sans" -> "AbletonSans-Medium.ttf").
    public let familyToFileName: [String: String]
    /// Font families declared in bundled `.css` `@font-face` rules (for Electron/web-based apps).
    public let declaredCSSFamilies: [String]

    public init(
        appName: String,
        bundlePath: String,
        bundledFamilies: [String],
        familyToFileName: [String: String],
        declaredCSSFamilies: [String] = []
    ) {
        self.appName = appName
        self.bundlePath = bundlePath
        self.bundledFamilies = bundledFamilies
        self.familyToFileName = familyToFileName
        self.declaredCSSFamilies = declaredCSSFamilies
    }

    public var allDeclaredFamilies: Set<String> {
        Set(bundledFamilies).union(declaredCSSFamilies)
    }
}

/// Directly inspects macOS `.app` bundles on disk (read-only) to extract their bundled fonts
/// (`Info.plist` `ATSApplicationFontsPath`, `.ttf`/`.otf` files, and `.css` `@font-face` declarations)
/// and registers bundled fonts process-locally with `CTFontManager`.
public final class AppBundleInspector: @unchecked Sendable {
    public static let shared = AppBundleInspector()

    static let log = Logger(subsystem: "com.fontify.inspector", category: "AppBundleInspector")

    private let cache = OSAllocatedUnfairLock<[String: AppBundleFontProfile]>(initialState: [:])

    public init() {}

    /// Returns cached or freshly inspected font profile for a `.app` bundle URL.
    public func inspectAppBundle(at bundleURL: URL) -> AppBundleFontProfile {
        let path = bundleURL.path
        if let existing = cache.withLock({ $0[path] }) {
            return existing
        }

        let profile = Self.scanBundle(at: bundleURL)
        cache.withLock { $0[path] = profile }
        return profile
    }

    /// Returns all currently cached app profiles that bundle at least one font.
    public func knownAppsWithBundledFonts() -> [AppBundleFontProfile] {
        cache.withLock { dict in
            dict.values
                .filter { !$0.bundledFamilies.isEmpty }
                .sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
        }
    }

    private static func scanBundle(at bundleURL: URL) -> AppBundleFontProfile {
        let fm = FileManager.default
        let appName = bundleURL.deletingPathExtension().lastPathComponent
        let contentsURL = bundleURL.appendingPathComponent("Contents")

        var searchRoots: [URL] = []

        // 1. Check Apple's official Info.plist key: ATSApplicationFontsPath
        let plistURL = contentsURL.appendingPathComponent("Info.plist")
        if let plistData = try? Data(contentsOf: plistURL),
           let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
           let atsFontsPath = plist["ATSApplicationFontsPath"] as? String,
           !atsFontsPath.isEmpty {
            let atsURL = contentsURL.appendingPathComponent("Resources").appendingPathComponent(atsFontsPath)
            if fm.fileExists(atPath: atsURL.path) {
                searchRoots.append(atsURL)
            }
        }

        // 2. Standard macOS / Qt / JUCE / Electron font locations
        let standardSubpaths = [
            "App-Resources/Fonts",
            "Resources/Fonts",
            "Resources/fonts",
            "Resources/app/fonts",
            "Resources/app/dist",
            "Resources/app.asar.unpacked",
            "Resources"
        ]
        for sub in standardSubpaths {
            let u = contentsURL.appendingPathComponent(sub)
            if fm.fileExists(atPath: u.path) && !searchRoots.contains(u) {
                searchRoots.append(u)
            }
        }

        let skippedDirNames: Set<String> = [
            "node_modules", "docs", "examples", "samples", "presets", "help",
            "manuals", "tutorials", "python", "max", "c74", "packages", "locales"
        ]

        var fontFiles: [URL] = []
        var cssFiles: [URL] = []
        var visitedPaths = Set<String>()

        for root in searchRoots {
            collectFiles(
                in: root,
                depth: 0,
                maxDepth: root.lastPathComponent == "Resources" ? 3 : 4,
                skippedDirNames: skippedDirNames,
                visited: &visitedPaths,
                fontFiles: &fontFiles,
                cssFiles: &cssFiles
            )
        }

        // 3. Electron `app.asar` extraction (supports .ttf, .otf, .woff, .woff2 natively on macOS 15!)
        //    Electron ships both its fonts *and* its CSS inside the archive, so the stylesheet text
        //    has to come from here too — scanning the disk alone finds no CSS for most Electron apps.
        var asarCSSText: [String] = []
        for asarName in ["Resources/app.asar", "Resources/default_app.asar"] {
            let asarURL = contentsURL.appendingPathComponent(asarName)
            guard fm.fileExists(atPath: asarURL.path) else { continue }
            let harvest = harvestFromASAR(asarURL: asarURL, appName: appName)
            fontFiles.append(contentsOf: harvest.fontURLs)
            asarCSSText.append(contentsOf: harvest.cssText)
        }

        // Register discovered .ttf / .otf / .woff / .woff2 files process-locally & read their CoreText family names
        var familyToFile: [String: String] = [:]
        var discoveredFamilies: Set<String> = []

        for url in fontFiles.prefix(80) {
            // Registration can legitimately fail (WOFF2 support varies by OS version, a file may
            // already be registered by another app's scan). Read the descriptors regardless, and
            // only log genuine failures so a silently empty profile is diagnosable.
            var cfError: Unmanaged<CFError>?
            let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &cfError)
            if !registered, let err = cfError?.takeRetainedValue() {
                let code = CFErrorGetCode(err)
                // kCTFontManagerErrorAlreadyRegistered == 105
                if code != 105 {
                    Self.log.debug("Font registration failed for \(url.lastPathComponent, privacy: .public): \(code)")
                }
            }

            guard let descriptors = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else {
                continue
            }
            for desc in descriptors {
                if let family = CTFontDescriptorCopyAttribute(desc, kCTFontFamilyNameAttribute) as? String,
                   !family.isEmpty, !family.hasPrefix(".") {
                    discoveredFamilies.insert(family)
                    if familyToFile[family] == nil {
                        familyToFile[family] = url.lastPathComponent
                    }
                }
            }
        }

        // Extract font family declarations from bundled CSS — both `@font-face` blocks and the
        // `font-family:` stacks / custom properties that say which family the UI actually *uses*.
        var cssFamilies: Set<String> = []
        for cssURL in cssFiles.prefix(16) {
            guard let attrs = try? fm.attributesOfItem(atPath: cssURL.path),
                  let size = attrs[.size] as? Int, size <= 4_000_000,
                  let text = try? String(contentsOf: cssURL, encoding: .utf8) else { continue }
            cssFamilies.formUnion(extractCSSFamilies(from: text))
        }
        for text in asarCSSText {
            cssFamilies.formUnion(extractCSSFamilies(from: text))
        }

        return AppBundleFontProfile(
            appName: appName,
            bundlePath: bundleURL.path,
            bundledFamilies: Array(discoveredFamilies).sorted(),
            familyToFileName: familyToFile,
            declaredCSSFamilies: Array(cssFamilies).sorted()
        )
    }

    private static func collectFiles(
        in dir: URL,
        depth: Int,
        maxDepth: Int,
        skippedDirNames: Set<String>,
        visited: inout Set<String>,
        fontFiles: inout [URL],
        cssFiles: inout [URL]
    ) {
        guard depth <= maxDepth, fontFiles.count < 80 else { return }
        guard visited.insert(dir.path).inserted else { return }

        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for item in items {
            let nameLower = item.lastPathComponent.lowercased()
            let ext = item.pathExtension.lowercased()

            if ext == "ttf" || ext == "otf" || ext == "woff2" || ext == "woff" {
                if nameLower.contains("icon") || nameLower.contains("glyph") ||
                   nameLower.contains("awesome") || nameLower.contains("emoji") ||
                   nameLower.contains("symbol") || nameLower.contains("codicon") {
                    continue
                }
                fontFiles.append(item)
                continue
            }

            if ext == "css" && cssFiles.count < 16 {
                cssFiles.append(item)
                continue
            }

            if let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory, isDir {
                if nameLower.hasSuffix(".lproj") || nameLower.hasSuffix(".app") ||
                   nameLower.hasSuffix(".framework") || skippedDirNames.contains(nameLower) {
                    continue
                }
                collectFiles(
                    in: item,
                    depth: depth + 1,
                    maxDepth: maxDepth,
                    skippedDirNames: skippedDirNames,
                    visited: &visited,
                    fontFiles: &fontFiles,
                    cssFiles: &cssFiles
                )
            }
        }
    }

    /// Generic CSS keywords that are never a real family name.
    private static let cssGenericFamilies: Set<String> = [
        "inherit", "initial", "unset", "revert", "revert-layer", "default",
        "serif", "sans-serif", "monospace", "cursive", "fantasy",
        "system-ui", "ui-serif", "ui-sans-serif", "ui-monospace", "ui-rounded",
        "-apple-system", "blinkmacsystemfont", "blinkmacsystemfont,",
        "emoji", "math", "fangsong", "none", "auto"
    ]

    /// Pulls candidate family names out of a stylesheet.
    ///
    /// Three sources, because `@font-face` alone only lists fonts the app *ships*, not the ones it
    /// *renders with* (which may be a system font named only in a `font-family` stack):
    /// 1. `@font-face { font-family: X }` — self-hosted faces.
    /// 2. `font-family: A, B, sans-serif` — resolution stacks, taking every non-generic entry.
    /// 3. `--font-sans: Inter, ...` — custom properties, the modern way design systems declare type.
    static func extractCSSFamilies(from css: String) -> Set<String> {
        var results: Set<String> = []

        // 1 + 2: every `font-family` declaration, wherever it appears.
        //    The shorthand `font: 500 13px/1.4 Inter, sans-serif` is intentionally not parsed —
        //    disambiguating it from other `font-*` properties produces more noise than signal.
        for value in matchValues(in: css, pattern: #"font-family\s*:\s*([^;}!]+)"#) {
            results.formUnion(familiesFromStack(value))
        }

        // 3: custom properties whose name suggests typography.
        for (name, value) in matchPairs(in: css, pattern: #"(--[A-Za-z0-9_-]*(?:font|type|family)[A-Za-z0-9_-]*)\s*:\s*([^;}!]+)"#) {
            // Skip numeric/size-ish tokens (`--font-size-sm: 13px`, `--font-weight-bold: 600`).
            let lowerName = name.lowercased()
            if lowerName.contains("size") || lowerName.contains("weight") ||
               lowerName.contains("height") || lowerName.contains("spacing") {
                continue
            }
            results.formUnion(familiesFromStack(value))
        }

        return results
    }

    /// Splits a `font-family` value into individual family names, dropping generics and junk.
    private static func familiesFromStack(_ raw: String) -> [String] {
        raw.split(separator: ",").compactMap { piece in
            var name = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            // Strip matching quotes.
            if name.count >= 2,
               let first = name.first, let last = name.last,
               first == last, first == "\"" || first == "'" {
                name = String(name.dropFirst().dropLast())
            }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)

            guard !name.isEmpty, name.count <= 48 else { return nil }
            // A var() reference or interpolation, not a name.
            guard !name.contains("var("), !name.contains("("), !name.hasPrefix("--") else { return nil }
            guard !cssGenericFamilies.contains(name.lowercased()) else { return nil }
            // Real family names start with a letter.
            guard let first = name.unicodeScalars.first,
                  CharacterSet.letters.contains(first) else { return nil }
            return name
        }
    }

    private static func matchValues(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges >= 2, let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
    }

    private static func matchPairs(in text: String, pattern: String) -> [(String, String)] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: range).compactMap { m in
            guard m.numberOfRanges >= 3,
                  let kr = Range(m.range(at: 1), in: text),
                  let vr = Range(m.range(at: 2), in: text) else { return nil }
            return (String(text[kr]), String(text[vr]))
        }
    }

    /// Extracts font files (`.ttf`, `.otf`, `.woff2`, `.woff`) from an Electron `app.asar` into a local cache dir
    /// so `CTFontManagerRegisterFontsForURL` can register them process-locally, and reads the
    /// archive's stylesheets in-memory so their family declarations can be parsed.
    private static func harvestFromASAR(
        asarURL: URL,
        appName: String
    ) -> (fontURLs: [URL], cssText: [String]) {
        guard let reader = ASARReader(url: asarURL) else {
            return ([], [])
        }

        let fm = FileManager.default
        let safeAppDir = appName.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let cacheRoot = fm.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("com.fontify.inspector/asar-fonts/\(safeAppDir)")
            ?? fm.temporaryDirectory.appendingPathComponent("fontify-asar-fonts/\(safeAppDir)")

        try? fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)

        // `reader.entries` is already sorted most-likely-primary first; drop non-Latin script
        // subsets so the 24-file budget isn't spent on CJK/Cyrillic chunks.
        let prioritized = reader.entries
            .filter { entry in
                let lower = entry.fileName.lowercased()
                return !lower.contains("cyrillic") && !lower.contains("vietnamese") &&
                       !lower.contains("greek") && !lower.contains("devanagari") &&
                       !lower.contains("arabic") && !lower.contains("hebrew")
            }
            .prefix(24)

        var extractedURLs: [URL] = []
        for entry in prioritized {
            // Entry names collide across directories inside an asar (every Google Fonts chunk is
            // `font.woff2`), so key the cache file on the archive path, not the bare name.
            let destURL = cacheRoot.appendingPathComponent(cacheFileName(for: entry))
            if fm.fileExists(atPath: destURL.path) {
                extractedURLs.append(destURL)
                continue
            }
            if let data = reader.readData(for: entry) {
                do {
                    try data.write(to: destURL, options: .atomic)
                    extractedURLs.append(destURL)
                } catch {
                    continue
                }
            }
        }

        // Stylesheets are parsed in memory — no need to write them out.
        var cssText: [String] = []
        for entry in reader.stylesheets.prefix(12) {
            if let data = reader.readData(for: entry),
               let text = String(data: data, encoding: .utf8) {
                cssText.append(text)
            }
        }

        return (extractedURLs, cssText)
    }

    /// Flattens an asar entry path into a collision-free, filesystem-safe cache filename while
    /// preserving the extension (CoreText dispatches on it).
    private static func cacheFileName(for entry: ASARReader.Entry) -> String {
        let ext = (entry.fileName as NSString).pathExtension
        let stem = entry.path
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        let trimmed = String(stem.suffix(120))
        return ext.isEmpty ? trimmed : "\(((trimmed as NSString).deletingPathExtension)).\(ext)"
    }
}
