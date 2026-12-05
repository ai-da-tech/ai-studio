import Environments
import Foundation

/// JetBrains' Kotlin language server, the one VS Code's Kotlin extension runs: completions and problems for Kotlin
/// in Gradle and Maven projects, and a debugger for JVM programs, which the server starts on a port when asked. It
/// carries its own Java runtime. A pinned release for the host's system is fetched once into a cache folder there
/// (about 370 MB) and checked against its SHA-256; a sandbox made with the kotlin kit has it already.
public enum KotlinLSP {
    public static let version = "271.3588.0"

    /// The release's archives by `uname -s` and `uname -m`: macOS's are zip archives (`.sit`), Linux's tarballs.
    static let archives: [(system: String, file: String, sha256: String)] = [
        ("Darwin arm64", "kotlin-server-\(version)-aarch64.sit", "db72f02b4a70936133d66ffbe7540bbed1da3740ab4822dc6684edd04e51b296"),
        ("Darwin*", "kotlin-server-\(version).sit", "75685e727b7bb0adcc9d17d9a955d108e4bf6e6c19a6ec838d97315da50cb85a"),
        ("Linux aarch64|Linux arm64", "kotlin-server-\(version)-aarch64.tar.gz", "a31835754904fb6286a974bb415edbde971a19fb81646fd431601f57cf33ff52"),
        ("*", "kotlin-server-\(version).tar.gz", "0232cf959ff59e138c7ce2e8665018ca4622cad1088d63aa727e5b4f6ce73717"),
    ]

    /// Finds the server — the kit's, else the cache's — fetching it where missing, and starts it on standard input.
    static let script: String = {
        let cases = archives.map { "\($0.system.replacingOccurrences(of: " ", with: "\\ ")) ) file=\($0.file); sum=\($0.sha256);;" }.joined(separator: " ")
        let lines = [
            "cache=\"${XDG_CACHE_HOME:-$HOME/.cache}/ai-studio\"; dir=\"$cache/kotlin-server-\(version)\"",
            // A sandbox made with AI Studio's kotlin kit has it in /usr/local/lib/ai-studio.
            "[ -x /usr/local/lib/ai-studio/kotlin-server-\(version)/bin/intellij-server ] && dir=/usr/local/lib/ai-studio/kotlin-server-\(version)",
            "if [ ! -x \"$dir/bin/intellij-server\" ]; then",
            "case \"$(uname -s) $(uname -m)\" in \(cases) esac",
            "sum() { (shasum -a 256 \"$1\" 2>/dev/null || sha256sum \"$1\") | cut -d' ' -f1; }",
            "echo 'Fetching the Kotlin language server \(version) (about 370 MB)…' >&2; mkdir -p \"$cache\" && tmp=\"$cache/$file.$$\"",
            "curl -fsSL \"https://download.jetbrains.com/language-server/kotlin-server/\(version)/$file\" -o \"$tmp\" || exit 1",
            "if [ \"$(sum \"$tmp\")\" != \"$sum\" ]; then rm -f \"$tmp\"; echo 'The Kotlin language server download doesn’t match its checksum.' >&2; exit 1; fi",
            // A folder of this process's own, moved into place whole: two starts at once each fetch.
            "part=\"$dir.part.$$\"; rm -rf \"$part\" && mkdir -p \"$part\" || exit 1",
            "case \"$file\" in *.sit) unzip -q \"$tmp\" -d \"$part\";; *) tar -xzf \"$tmp\" -C \"$part\";; esac || { rm -rf \"$part\" \"$tmp\"; exit 1; }",
            "rm -f \"$tmp\"",
            // The server's folder is the one above `bin/intellij-server`, however the archive nests it.
            "found=$(find \"$part\" -path '*/bin/intellij-server' | head -1); [ -n \"$found\" ] || { rm -rf \"$part\"; echo 'The Kotlin language server archive has no bin/intellij-server.' >&2; exit 1; }",
            "if [ ! -x \"$dir/bin/intellij-server\" ]; then rm -rf \"$dir\" && mv \"$(dirname \"$(dirname \"$found\")\")\" \"$dir\" || exit 1; fi; rm -rf \"$part\"",
            "fi",
            // Its debugger launches programs with the host's Java, which on a Mac may be only macOS's stub.
            JavaRuntime.longTermFinder,
            "exec \"$dir/bin/intellij-server\" --stdio",
        ]
        return lines.joined(separator: "\n")
    }()
}
