import Foundation

/// What to do with a link that came from content: a document, a package's
/// README or metadata, the docs, or tinymist. Such links are written by
/// whoever wrote the content, so a click must never launch an app or a
/// script on its own.
public enum LinkAction: Equatable {
    /// a web page or an email: open it
    case open
    /// a local file: show it in Finder, never open (and so launch) it
    case reveal
    /// another app's URL scheme: ask first
    case ask
    /// nothing a click should do (javascript:, data:, ...)
    case refuse

    public static func of(_ url: URL) -> LinkAction {
        switch url.scheme?.lowercased() ?? "" {
        case "http", "https":
            return (url.host ?? "").isEmpty ? .refuse : .open
        case "mailto":
            return .open
        case "file":
            return url.path.isEmpty ? .refuse : .reveal
        case "", "javascript", "data", "blob", "about", "vbscript":
            return .refuse
        default:
            return .ask
        }
    }
}

public enum Links {
    /// `url` is `scheme://host:port/…` exactly; a prefix test would let
    /// port 1234 match 12345, or 127.0.0.1 match 127.0.0.1.evil.example.
    public static func isOrigin(_ url: URL, scheme: String, host: String, port: Int) -> Bool {
        url.scheme?.lowercased() == scheme && url.host?.lowercased() == host && url.port == port
    }

    /// `url` is on `domain` or one of its subdomains, over https.
    public static func isOnDomain(_ url: URL, _ domain: String) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == domain || host.hasSuffix("." + domain)
    }

    /// `url` without its `#fragment`.
    public static func withoutFragment(_ url: URL) -> String {
        url.absoluteString.components(separatedBy: "#").first ?? url.absoluteString
    }
}
