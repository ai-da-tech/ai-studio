import CodeEditLanguages
import Foundation

/// Which language a file is, for highlighting: CodeEdit's detection by extension and shebang, after the names
/// it misses — Dockerfile variants, Makefiles, more C++, Python and JSON extensions, shell dotfiles.
public enum EditorLanguages {
    public static func detect(url: URL, text: String) -> CodeLanguage {
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        if name.hasPrefix("Dockerfile") || name.hasPrefix("Containerfile") || ext == "dockerfile" || ext == "containerfile" {
            return .dockerfile
        }
        // There is no Make grammar; the shell's is closest — variables, recipes, comments.
        if ["Makefile", "makefile", "GNUmakefile"].contains(name) || ext == "mk" || ext == "make" {
            return .bash
        }
        if name.hasPrefix(".env") || ["zsh", "zshrc", "envrc", "profile"].contains(ext) || [".zshrc", ".bashrc", ".bash_profile", ".zprofile"].contains(name) {
            return .bash
        }
        switch ext {
        case "cxx", "hxx", "hh", "ipp", "tpp", "inl", "cu", "cuh": return .cpp
        case "pyi", "pyw": return .python
        case "jsonc", "json5", "arb", "xcstrings", "code-workspace": return .json
        case "csx": return .cSharp
        case "yml", "yaml": return .yaml
        // Vue is highlighted by its own grammar (VueSyntax); HTML's comments and tag pairs suit it otherwise.
        case "vue": return .html
        // There is no XML grammar; HTML's colours XML's tags, attributes, values and comments the same way.
        case "xml", "xsd", "xsl", "xslt", "xaml", "plist", "svg", "pom", "csproj", "fsproj", "vbproj", "props", "targets",
             "resx", "storyboard", "xib", "entitlements", "wsdl", "rss", "atom", "xliff", "xlf", "kml", "gpx", "drawio":
            return .html
        default: break
        }
        // CodeEdit reads a shebang or a modeline from the file's start when the name says nothing.
        return CodeLanguage.detectLanguageFrom(url: url, prefixBuffer: String(text.prefix(512)), suffixBuffer: String(text.suffix(512)))
    }
}
