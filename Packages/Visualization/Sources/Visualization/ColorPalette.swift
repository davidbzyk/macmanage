import Foundation
import Scanner

/// File-category-driven color palette for treemap cells. Returns a hue value (0–1) per
/// file/folder name; the view layer derives the actual `Color` via HSB so dark/light mode
/// adaptation can apply at draw time. Pure value type, `Sendable`.
public struct ColorPalette: Sendable {
    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    /// The hue for a node. Directories get a dimmed neutral value; files are classified
    /// by extension; everything that doesn't match a category falls into the `.other` bucket.
    public func hue(forName name: String, flags: UInt8) -> Double {
        if NodeFlags.has(NodeFlags.isDirectory, in: flags) {
            // Directories use a slate-blue neutral; the depth-based shading happens at draw time.
            return 0.58
        }
        let lower = name.lowercased()
        // Identify extension (last dot, no slash in the substring).
        if let dotRange = lower.range(of: ".", options: .backwards),
           dotRange.upperBound != lower.endIndex {
            let ext = String(lower[dotRange.upperBound...])
            for entry in entries {
                if entry.extensions.contains(ext) { return entry.hue }
            }
        }
        // Whole-name match for things like ".cache" or "node_modules".
        for entry in entries {
            if entry.nameTokens.contains(where: { lower.contains($0) }) { return entry.hue }
        }
        return 0.0 // "other"
    }
}

public extension ColorPalette {
    struct Entry: Sendable, Equatable {
        public let category: String
        public let hue: Double                  // 0–1
        public let extensions: Set<String>
        public let nameTokens: Set<String>      // substring match (e.g. "cache")

        public init(category: String, hue: Double, extensions: Set<String>, nameTokens: Set<String> = []) {
            self.category = category
            self.hue = hue
            self.extensions = extensions
            self.nameTokens = nameTokens
        }
    }

    /// Default palette — seven category buckets.
    static let `default` = ColorPalette(entries: [
        // Documents — blue
        Entry(category: "documents", hue: 0.62, extensions: [
            "txt", "md", "rtf", "pdf", "doc", "docx", "pages", "key", "ppt", "pptx",
            "xls", "xlsx", "numbers", "csv", "json", "yaml", "yml", "xml", "html", "htm",
        ]),
        // Movies — purple
        Entry(category: "movies", hue: 0.78, extensions: [
            "mp4", "m4v", "mov", "mkv", "avi", "wmv", "flv", "webm", "mpg", "mpeg", "3gp",
        ]),
        // Music — green
        Entry(category: "music", hue: 0.35, extensions: [
            "mp3", "m4a", "aac", "wav", "flac", "ogg", "aiff", "alac",
        ]),
        // Images — teal
        Entry(category: "images", hue: 0.50, extensions: [
            "jpg", "jpeg", "png", "gif", "tif", "tiff", "bmp", "heic", "heif", "webp", "raw",
        ]),
        // Apps — orange
        Entry(category: "apps", hue: 0.08, extensions: ["app", "ipa", "dmg", "pkg"]),
        // Code — red
        Entry(category: "code", hue: 0.97, extensions: [
            "swift", "py", "js", "ts", "jsx", "tsx", "rb", "go", "rs", "c", "cpp", "h", "hpp",
            "m", "mm", "java", "kt", "cs", "sh", "bash", "zsh", "lua", "pl", "php",
        ]),
        // Caches — gray neutral
        Entry(category: "caches", hue: 0.0, extensions: ["log", "tmp", "bak", "lock"], nameTokens: [
            "cache", "tmp", "trash", "logs",
        ]),
    ])
}
