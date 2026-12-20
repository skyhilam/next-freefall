import Foundation

/// An app, plain folder, web link or mail draft.
///
/// Pure: the file system is injected, so tests need no real apps. Paths
/// resolve only to existing plain folders (never a file, a package or a
/// program); names resolve to a well-known home folder ("downloads",
/// "desktop") or to `<name>.app` in the usual application folders,
/// case-insensitively. The client opens folders in Finder and apps with
/// NSWorkspace; nothing here launches anything.
public enum OpenTarget: Equatable, Sendable {
    case folder(path: String)
    case previewFile(path: String)
    case app(path: String)
    case link(url: URL, browser: URL?)

    /// Standard user folders where read-only image/PDF files may be opened in Preview.
    public static let previewFolders: [String] = ["Downloads", "Desktop", "Documents", "Pictures"]
    /// Strict allowlist of non-executable read-only image and PDF extensions.
    public static let previewExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "tiff", "tif", "bmp", "pdf",
    ]

    public enum LinkError: String, Error {
        case scheme = "open_scheme_refused"
        case invalid = "open_invalid_url"
    }

    /// A refused scheme never falls through to an application lookup.
    public static func linkURL(_ name: String) throws -> URL? {
        let text = name.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) != nil else { return nil }
        let scheme = text.prefix { $0 != ":" }.lowercased()
        guard ["http", "https", "mailto"].contains(scheme) else { throw LinkError.scheme }
        guard text.count <= 200, !text.contains("\\"),
              let decoded = text.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: text, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil else { throw LinkError.invalid }
        if scheme == "mailto" {
            guard parts.host == nil, parts.fragment == nil,
                  parts.percentEncodedPath.range(of: #"^[^@/:,;?&%]+@[\w.-]+$"#, options: .regularExpression) != nil,
                  (parts.queryItems ?? []).allSatisfy({ ["subject", "body"].contains($0.name.lowercased()) && $0.value != nil })
            else { throw LinkError.invalid }
        } else {
            guard let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%"),
                  parts.port.map({ (1...65535).contains($0) }) ?? true else { throw LinkError.invalid }
        }
        return url
    }

    /// Spoken folder names -> path under the home folder ("" = home itself),
    /// or an absolute path.
    public static let folders: [String: String] = [
        "home": "", "home folder": "", "desktop": "Desktop", "documents": "Documents", "downloads": "Downloads",
        "pictures": "Pictures", "music": "Music", "movies": "Movies", "public": "Public",
        "applications": "/Applications",
    ]

    public static func appDirectories(home: String) -> [String] {
        ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
         home + "/Applications"]
    }

    /// - Parameters:
    ///   - isFolder: true when `path` is an existing plain folder (not a package).
    ///   - list: the entry names of a directory.
    ///   - isFile: optional predicate returning true for an existing non-package regular file.
    ///   - realPath: optional symlink resolver (defaults to identity for pure callers/tests).
    public static func resolve(_ name: String, home: String, isFolder: (String) -> Bool,
                               list: (String) -> [String],
                               isFile: ((String) -> Bool)? = nil,
                               realPath: (String) -> String = { $0 }) -> OpenTarget? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("\0") else { return nil }
        if n.hasPrefix("/") || n == "~" || n.hasPrefix("~/") {
            let raw = n.hasPrefix("~") ? home + n.dropFirst() : n
            let path = (raw as NSString).standardizingPath
            if isFolder(path) { return .folder(path: path) }
            guard let isFile else { return nil }
            return resolvePreviewFile(path, home: home, isFile: isFile, list: list, realPath: realPath)
        }
        let low = n.lowercased()
        if let sub = folders[low] {
            let path = sub.hasPrefix("/") ? sub : sub.isEmpty ? home : home + "/" + sub
            if isFolder(path) { return .folder(path: path) }
        }
        if let isFile, let slash = n.firstIndex(of: "/") {
            let head = String(n[..<slash]).lowercased()
            if let folder = previewFolders.first(where: { $0.lowercased() == head }) {
                let tail = String(n[n.index(after: slash)...])
                let path = ((home + "/" + folder + "/" + tail) as NSString).standardizingPath
                return resolvePreviewFile(path, home: home, isFile: isFile, list: list, realPath: realPath)
            }
        }
        guard !n.contains("/") else { return nil }
        let want = low.hasSuffix(".app") ? low : low + ".app"
        for dir in appDirectories(home: home) {
            if let hit = list(dir).first(where: { $0.lowercased() == want }) { return .app(path: dir + "/" + hit) }
        }
        return nil
    }

    private static func hasHiddenComponent(_ path: String) -> Bool {
        (path as NSString).pathComponents.contains { $0.hasPrefix(".") && $0 != "/" }
    }

    private static func normalizeSpaces(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2007}", with: " ")
            .replacingOccurrences(of: "\u{2009}", with: " ")
    }

    private static func resolvePreviewFile(_ path: String, home: String, isFile: (String) -> Bool,
                                           list: (String) -> [String],
                                           realPath: (String) -> String) -> OpenTarget? {
        guard !hasHiddenComponent(path),
              previewExtensions.contains(URL(fileURLWithPath: path).pathExtension.lowercased()) else {
            return nil
        }
        let allowedRoots = previewFolders.map { realPath(((home + "/" + $0) as NSString).standardizingPath) }
        func isSafeResolvedFile(_ resolved: String) -> Bool {
            !hasHiddenComponent(resolved)
                && previewExtensions.contains(URL(fileURLWithPath: resolved).pathExtension.lowercased())
                && allowedRoots.contains { resolved.hasPrefix($0 + "/") }
        }
        if isFile(path) {
            let resolved = realPath(path)
            return isSafeResolvedFile(resolved) ? .previewFile(path: resolved) : nil
        }
        let parent = (path as NSString).deletingLastPathComponent
        let resolvedParent = realPath(parent)
        guard !hasHiddenComponent(resolvedParent),
              allowedRoots.contains(where: { resolvedParent == $0 || resolvedParent.hasPrefix($0 + "/") }) else {
            return nil
        }
        let want = normalizeSpaces((path as NSString).lastPathComponent)
        let hits = list(parent).filter { !$0.hasPrefix(".") && normalizeSpaces($0) == want }
        guard hits.count == 1 else { return nil }
        let candidate = parent + "/" + hits[0]
        guard isFile(candidate) else { return nil }
        let resolved = realPath(candidate)
        return isSafeResolvedFile(resolved) ? .previewFile(path: resolved) : nil
    }
}
