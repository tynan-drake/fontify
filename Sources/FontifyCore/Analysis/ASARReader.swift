import Foundation

/// Lightweight, read-only pure-Swift reader for Electron `app.asar` archives.
/// Parses the 16-byte Chromium Pickle header + UTF-8 JSON directory tree and extracts
/// specific font/CSS entries on demand without loading the entire archive into memory.
public struct ASARReader: Sendable {
    public enum EntryKind: Sendable {
        case font
        case stylesheet
    }

    public struct Entry: Sendable {
        public let path: String
        public let fileName: String
        public let offset: UInt64
        public let size: UInt64
        public let kind: EntryKind
    }

    private let fileURL: URL
    private let baseDataOffset: UInt64

    /// Font entries, ordered deterministically most-likely-primary first.
    public let entries: [Entry]

    /// Stylesheet entries, ordered deterministically smallest-first.
    /// Electron apps almost always ship their CSS inside the asar, so `@font-face` and
    /// `font-family` stacks are only discoverable here — not on disk.
    public let stylesheets: [Entry]

    public init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        // Chromium Pickle header for ASAR:
        // [0..3]  uint32: pickle payload size (usually 4)
        // [4..7]  uint32: header_size (aligned JSON pickle size)
        // [8..11] uint32: header_pickle_payload_size
        // [12..15] uint32: header_string_length (exact UTF-8 JSON byte count)
        guard let prefix = try? handle.read(upToCount: 16), prefix.count == 16 else {
            return nil
        }

        let headerSize = prefix.withUnsafeBytes { $0.load(fromByteOffset: 4, as: UInt32.self) }
        let jsonLen = prefix.withUnsafeBytes { $0.load(fromByteOffset: 12, as: UInt32.self) }

        // Sanity cap: header JSON should be under 32 MB
        guard jsonLen > 2, jsonLen < 32 * 1024 * 1024, headerSize >= jsonLen else {
            return nil
        }

        guard let jsonData = try? handle.read(upToCount: Int(jsonLen)), jsonData.count == Int(jsonLen) else {
            return nil
        }

        guard let root = (try? JSONSerialization.jsonObject(with: jsonData)) as? [String: Any] else {
            return nil
        }

        self.fileURL = url
        self.baseDataOffset = 8 + UInt64(headerSize)

        var fonts: [Entry] = []
        var styles: [Entry] = []
        Self.walk(node: root, prefix: "", fonts: &fonts, styles: &styles)

        // `[String: Any]` iteration order comes from Swift's per-process-seeded hashing, so the
        // raw walk order differs between launches. Sort explicitly — otherwise *which* fonts get
        // extracted (and therefore which font can win a match) varies run to run.
        self.entries = fonts.sorted(by: Self.fontPriority)
        self.stylesheets = styles.sorted {
            $0.size != $1.size ? $0.size < $1.size : $0.path < $1.path
        }
    }

    /// Ranks font entries so the primary Latin text faces come first and subsetted or
    /// non-Latin chunks come last. Ties break on path for stability.
    private static func fontPriority(_ a: Entry, _ b: Entry) -> Bool {
        let sa = subsetPenalty(a.fileName)
        let sb = subsetPenalty(b.fileName)
        if sa != sb { return sa < sb }

        // Variable fonts carry every weight in one file — prefer them.
        let va = isVariable(a.fileName) ? 0 : 1
        let vb = isVariable(b.fileName) ? 0 : 1
        if va != vb { return va < vb }

        // Then prefer the core text weights over display/italic extremes.
        let wa = weightPriority(a.fileName)
        let wb = weightPriority(b.fileName)
        if wa != wb { return wa < wb }

        return a.path < b.path
    }

    private static func subsetPenalty(_ name: String) -> Int {
        let lower = name.lowercased()
        // Google Fonts-style unicode-range chunks: "inter-latin-ext-400-normal.woff2", "...-cyrillic-..."
        if lower.contains("latin-ext") || lower.contains("latinext") { return 2 }
        if lower.contains("subset") { return 2 }
        if lower.contains("latin") { return 0 }
        return 1
    }

    private static func isVariable(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.contains("variable") || lower.contains("-vf.") || lower.contains("var.")
    }

    private static func weightPriority(_ name: String) -> Int {
        let lower = name.lowercased()
        if lower.contains("italic") || lower.contains("oblique") { return 3 }
        if lower.contains("regular") || lower.contains("400") || lower.contains("normal") { return 0 }
        if lower.contains("medium") || lower.contains("500") { return 1 }
        if lower.contains("semibold") || lower.contains("600") || lower.contains("bold") { return 1 }
        return 2
    }

    private static func walk(
        node: [String: Any],
        prefix: String,
        fonts: inout [Entry],
        styles: inout [Entry]
    ) {
        guard let files = node["files"] as? [String: Any] else { return }
        for (name, rawVal) in files {
            guard let dict = rawVal as? [String: Any] else { continue }
            let fullPath = prefix.isEmpty ? name : "\(prefix)/\(name)"

            if dict["files"] != nil {
                // Skip huge non-font directories inside Electron apps
                let lower = name.lowercased()
                if lower == "node_modules" || lower == "locales" || lower == "docs" || lower == "tests" {
                    continue
                }
                walk(node: dict, prefix: fullPath, fonts: &fonts, styles: &styles)
                continue
            }

            // Skip unpacked entries (handled separately on disk)
            if (dict["unpacked"] as? Bool) == true { continue }

            let lower = name.lowercased()
            let isFont = lower.hasSuffix(".ttf") || lower.hasSuffix(".otf") ||
                         lower.hasSuffix(".woff2") || lower.hasSuffix(".woff")
            let isStylesheet = lower.hasSuffix(".css")
            guard isFont || isStylesheet else { continue }

            // Skip icon / emoji / glyph fonts
            if isFont, lower.contains("icon") || lower.contains("glyph") ||
               lower.contains("awesome") || lower.contains("emoji") ||
               lower.contains("symbol") || lower.contains("codicon") {
                continue
            }

            let sizeNum = (dict["size"] as? NSNumber)?.uint64Value ?? 0
            let offsetVal: UInt64?
            if let offStr = dict["offset"] as? String {
                offsetVal = UInt64(offStr)
            } else if let offNum = dict["offset"] as? NSNumber {
                offsetVal = offNum.uint64Value
            } else {
                offsetVal = nil
            }
            guard let off = offsetVal else { continue }

            if isFont {
                // Sanity cap: font file <= 20 MB
                guard sizeNum > 100, sizeNum <= 20 * 1024 * 1024 else { continue }
                fonts.append(Entry(path: fullPath, fileName: name, offset: off, size: sizeNum, kind: .font))
            } else {
                // Sanity cap: stylesheet <= 4 MB (minified app CSS is well under this)
                guard sizeNum > 16, sizeNum <= 4 * 1024 * 1024 else { continue }
                styles.append(Entry(path: fullPath, fileName: name, offset: off, size: sizeNum, kind: .stylesheet))
            }
        }
    }

    /// Reads the raw bytes for a single entry from the archive.
    public func readData(for entry: Entry) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }

        do {
            try handle.seek(toOffset: baseDataOffset + entry.offset)
            return try handle.read(upToCount: Int(entry.size))
        } catch {
            return nil
        }
    }
}
