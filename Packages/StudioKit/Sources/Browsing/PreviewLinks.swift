import Foundation

/// What opens in the preview panel beside a conversation, and how its addresses are typed and shown.
public enum PreviewLinks {
    /// Whether a link clicked in an agent's answer opens in the panel rather than the user's browser: a server on
    /// this Mac or on the project's host — `localhost`, `127.0.0.1`, `[::1]`, `0.0.0.0`, `*.localhost`, or one of
    /// `projectHosts` (an SSH host's name) at a port given — and, with the panel showing `shown`, a page of that
    /// same site. Every other link opens in the browser, whether the panel is open or not.
    public static func opensInPanel(_ url: URL, projectHosts: [String] = [], shown: URL? = nil) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host()?.lowercased(), !host.isEmpty else { return false }
        if isLoopback(host) { return true }
        if url.port != nil, projectHosts.map(hostName).contains(host) { return true }
        if let shown, let site = origin(shown), site == origin(url) { return true }
        return false
    }

    /// A host this Mac's own servers answer at — or, for a project elsewhere, its host's, through the tunnel.
    public static func isLoopback(_ host: String) -> Bool {
        let host = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1" || host == "0.0.0.0"
    }

    /// The machine an SSH destination names: `deploy@build.local:2222` is `build.local`.
    public static func hostName(_ destination: String) -> String {
        var name = destination.trimmingCharacters(in: .whitespaces).lowercased()
        if let at = name.lastIndex(of: "@") { name = String(name[name.index(after: at)...]) }
        if name.hasPrefix("[") { return String(name.dropFirst().prefix { $0 != "]" }) }
        if name.filter({ $0 == ":" }).count == 1, let colon = name.firstIndex(of: ":") { name = String(name[..<colon]) }
        return name
    }

    /// An address typed in the panel's bar: a scheme is added when missing — http for this machine's servers,
    /// https otherwise; nil for what the panel doesn't open, such as files.
    public static func address(_ typed: String) -> URL? {
        guard let url = BrowserPage.url(typed), let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "about" { return url.absoluteString == "about:blank" ? url : nil }
        guard scheme == "http" || scheme == "https", url.host()?.isEmpty == false else { return nil }
        return url
    }

    /// Whether the panel's page may go to `url`: the web and blank pages only — never a file of this Mac. A frame
    /// inside the page may also show data and blob addresses the page made itself.
    public static func allowsNavigation(to url: URL, mainFrame: Bool) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        if ["http", "https", "about"].contains(scheme) { return true }
        return !mainFrame && ["data", "blob"].contains(scheme)
    }

    /// The address as the user knows it: a project elsewhere is reached at `project.localhost`, shown as `localhost`.
    public static func shown(_ url: URL) -> URL {
        guard url.host()?.lowercased() == BrowserPage.tunnelHost,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        parts.host = "localhost"
        return parts.url ?? url
    }

    /// The address to load: for a project elsewhere, this Mac's `localhost` becomes the host's, through the tunnel.
    public static func loaded(_ url: URL, throughTunnel: Bool) -> URL {
        throughTunnel ? BrowserPage.throughTunnel(url) : url
    }

    /// Scheme, host and port, the port filled in from the scheme.
    private static func origin(_ url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), let host = url.host()?.lowercased() else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
        let local = isLoopback(host) || host == BrowserPage.tunnelHost
        return "\(scheme)://\(local ? "localhost" : host):\(port)"
    }
}
