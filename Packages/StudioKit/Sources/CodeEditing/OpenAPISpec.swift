import Foundation

/// Swagger and OpenAPI descriptions: YAML or JSON files whose top level says `openapi:` or `swagger:`.
public enum OpenAPISpec {
    /// Whether the file describes an API, by its extension and what its start says.
    public static func isSpec(fileName: String, text: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let start = String(text.prefix(4000))
        switch ext {
        case "yaml", "yml":
            return start.firstMatch(of: /(?m)^(?:openapi|swagger)\s*:/) != nil
        case "json":
            return start.firstMatch(of: /^\s*\{[\s\S]*?"(?:openapi|swagger)"\s*:/) != nil
        default:
            return false
        }
    }

    /// A page with Swagger UI showing the description: `bundle` and `css` are swagger-ui-dist's files. The
    /// description goes in as text and Swagger UI reads it, YAML or JSON, as it reads a URL's.
    public static func page(_ text: String, fileName: String, bundle: String, css: String) -> String {
        let yaml = ["yaml", "yml"].contains((fileName as NSString).pathExtension.lowercased())
        let literal = String(decoding: (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8), as: UTF8.self)
        let spec = String(literal.dropFirst().dropLast()).replacingOccurrences(of: "</", with: "<\\/")
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(MarkdownHTML.escape(fileName))</title>
        <style>\(css)</style>
        <style>
        :root { color-scheme: light dark; }
        body { margin: 0; background: #fff; min-height: 100vh; }
        /* No top bar, and not the address the description was read from: it is the file. */
        .swagger-ui .topbar, .swagger-ui .info .main a.link, .swagger-ui .info .main .url { display: none; }
        /* Swagger UI has no dark look of its own: its colours turned, the method colours kept. */
        @media (prefers-color-scheme: dark) {
          html { background: #1e1f22; }
          body { filter: invert(0.9) hue-rotate(180deg); }
          .swagger-ui .opblock-summary-method, .swagger-ui img { filter: invert(1) hue-rotate(180deg); }
        }
        </style></head>
        <body><div id="ui"></div>
        <script>\(bundle.replacingOccurrences(of: "</script", with: "<\\/script"))</script>
        <script>
        const spec = \(spec);
        const blob = new Blob([spec], { type: "\(yaml ? "application/yaml" : "application/json")" });
        window.ui = SwaggerUIBundle({ url: URL.createObjectURL(blob), dom_id: "#ui", deepLinking: false,
          presets: [SwaggerUIBundle.presets.apis], layout: "BaseLayout", defaultModelsExpandDepth: 1, docExpansion: "list" });
        </script></body></html>
        """
    }
}
