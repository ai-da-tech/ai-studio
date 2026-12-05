import AgentKit
import Foundation

/// Eclipse's Java language server, the one VS Code's, Neovim's and Zed's Java support run, with Microsoft's
/// java-debug plugin in it: completions and problems for Java, and the debugger, which the server starts on a port
/// when asked. It imports Maven and Gradle projects itself, and a lone file as a project of its own. A pinned
/// release is fetched once into a cache folder on the host and checked against its SHA-256; it needs Java 25 or
/// later there.
public enum JDTLS {
    public static let version = "1.63.0"
    static let build = "202610191322"
    static let sha256 = "b1f2abe0b3cccb462cf64fb4a5587c7d09df60cf8be7748b152cbd89d018bdc4"
    public static let debugVersion = "0.53.1"
    static let debugSHA256 = "4f4778d452a6a0665536f43ce4e32403a24be6593336b80dc85a322912859e24"

    /// Where the debug plugin is copied, so `initializationOptions` can name it on any host whatever its home.
    public static let debugBundle = "/tmp/ai-studio-java/com.microsoft.java.debug.plugin-\(debugVersion).jar"

    static let initializationOptions: JSONValue = .object([
        "bundles": .array([.string(debugBundle)]),
        "settings": .object(["java": .object([
            "autobuild": .object(["enabled": .bool(true)]),
            "import": .object(["gradle": .object(["enabled": .bool(true)]), "maven": .object(["enabled": .bool(true)])]),
        ])]),
    ])

    /// Finds Java 25 or later, fetches the server and the plugin where missing, and starts the server with its
    /// workspace data kept per project folder (the folder it starts in).
    static let script: String = {
        let archive = "jdt-language-server-\(version)-\(build).tar.gz"
        let jar = "com.microsoft.java.debug.plugin-\(debugVersion).jar"
        let lines = [
            "cache=\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio\"; dir=\"$cache/jdtls-\(version)\"; plugin=\"$cache/\(jar)\"",
            // A sandbox made with AI Studio's java kit has both in /usr/local/lib/ai-studio.
            "if [ -d /usr/local/lib/ai-studio/jdtls-\(version)/plugins ]; then dir=/usr/local/lib/ai-studio/jdtls-\(version); plugin=/usr/local/lib/ai-studio/\(jar); fi",
            "java=; for j in \"${JAVA_HOME:+$JAVA_HOME/bin/java}\" java /opt/homebrew/opt/openjdk/bin/java /opt/homebrew/opt/openjdk@25/bin/java /usr/local/opt/openjdk/bin/java; do [ -n \"$j\" ] || continue; v=$(\"$j\" -version 2>&1 | sed -n 's/.*version \"\\([0-9]*\\).*/\\1/p' | head -1); if [ -n \"$v\" ] && [ \"$v\" -ge 25 ] 2>/dev/null; then java=$j; break; fi; done",
            "[ -n \"$java\" ] || { echo 'The Java language server needs Java 25 or later on this host (JAVA_HOME or java on the PATH).' >&2; exit 127; }",
            "sum() { (shasum -a 256 \"$1\" 2>/dev/null || sha256sum \"$1\") | cut -d' ' -f1; }",
            "if [ ! -d \"$dir/plugins\" ]; then",
            // Into a folder of this process's own, moved into place whole: a server and a debugger starting at
            // once each fetch, and neither starts from the other's half-unpacked copy.
            "echo 'Fetching Eclipse JDT LS \(version)…' >&2; part=\"$dir.part.$$\"; mkdir -p \"$part\" && tmp=\"$part/\(archive)\"",
            "curl -fsSL \"https://download.eclipse.org/jdtls/milestones/\(version)/\(archive)\" -o \"$tmp\" || { rm -rf \"$part\"; exit 1; }",
            "if [ \"$(sum \"$tmp\")\" != \(sha256) ]; then rm -rf \"$part\"; echo 'The JDT LS download doesn’t match its checksum.' >&2; exit 1; fi",
            "tar -xzf \"$tmp\" -C \"$part\" && rm -f \"$tmp\" || { rm -rf \"$part\"; exit 1; }",
            "if [ -d \"$dir/plugins\" ]; then rm -rf \"$part\"; else rm -rf \"$dir\"; mv \"$part\" \"$dir\" || exit 1; fi",
            "fi",
            "mkdir -p \"$cache\"",
            "if [ ! -f \"$plugin\" ]; then",
            "curl -fsSL \"https://repo1.maven.org/maven2/com/microsoft/java/com.microsoft.java.debug.plugin/\(debugVersion)/\(jar)\" -o \"$cache/\(jar).part.$$\" || exit 1",
            "if [ \"$(sum \"$cache/\(jar).part.$$\")\" != \(debugSHA256) ]; then rm -f \"$cache/\(jar).part.$$\"; echo 'The java-debug download doesn’t match its checksum.' >&2; exit 1; fi",
            "mv -f \"$cache/\(jar).part.$$\" \"$cache/\(jar)\"",
            "fi",
            "mkdir -p /tmp/ai-studio-java && cp -f \"$plugin\" \(debugBundle).$$ 2>/dev/null && mv -f \(debugBundle).$$ \(debugBundle)",
            "case \"$(uname -s) $(uname -m)\" in Darwin\\ arm64) conf=config_mac_arm;; Darwin*) conf=config_mac;; Linux\\ aarch64|Linux\\ arm64) conf=config_linux_arm;; *) conf=config_linux;; esac",
            "data=\"$cache/jdtls-data/$(pwd | cksum | cut -d' ' -f1)\"; mkdir -p \"$data\"",
            // A Gradle project without a wrapper imports with the Gradle installed here, as it builds; otherwise the
            // server fetches the version its Tooling API was made with.
            "if [ -z \"$GRADLE_HOME\" ] && g=$(command -v gradle 2>/dev/null); then g=$(readlink -f \"$g\" 2>/dev/null || echo \"$g\"); h=$(dirname \"$(dirname \"$g\")\"); [ -d \"$h/libexec/lib\" ] && h=\"$h/libexec\"; ls \"$h\"/lib/gradle-*.jar >/dev/null 2>&1 && export GRADLE_HOME=\"$h\"; fi",
            "launcher=$(ls \"$dir\"/plugins/org.eclipse.equinox.launcher_*.jar | head -1)",
            // OSGi writes to its configuration area: the release's is shared and read-only (it may be a kit's, owned
            // by root), cascading to one of the user's — as JDT LS's own wrapper script does it.
            "config=\"$cache/jdtls-\(version)-$conf\"; mkdir -p \"$config\" || exit 1",
            "exec \"$java\" -Declipse.application=org.eclipse.jdt.ls.core.id1 -Dosgi.bundles.defaultStartLevel=4 -Declipse.product=org.eclipse.jdt.ls.core.product -Dlog.level=ALL -Xms256m -Xmx2G --add-modules=ALL-SYSTEM --add-opens java.base/java.util=ALL-UNNAMED --add-opens java.base/java.lang=ALL-UNNAMED -Dosgi.sharedConfiguration.area=\"$dir/$conf\" -Dosgi.sharedConfiguration.area.readOnly=true -Dosgi.checkConfiguration=true -Dosgi.configuration.cascaded=true -jar \"$launcher\" -configuration \"$config\" -data \"$data\"",
        ]
        return lines.joined(separator: "\n")
    }()
}
