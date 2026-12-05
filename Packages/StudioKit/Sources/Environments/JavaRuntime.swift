/// Java on a host for what AI Studio starts there: Run's Maven, Gradle and `java`, and the programs Kotlin's
/// debugger launches.
public enum JavaRuntime {
    /// Where `java` doesn't run — macOS's stub before a JDK is registered — Homebrew's OpenJDK goes first on the
    /// PATH and becomes JAVA_HOME, for Maven and Gradle too.
    public static let finder = finder(homebrew: ["openjdk", "openjdk@21"])

    /// The same, Homebrew's long-term releases first: Kotlin trails Java's newest (Kotlin 2.3 refuses Java 27's
    /// class files), so its builds go to the newest LTS installed.
    public static let longTermFinder = finder(homebrew: ["openjdk@25", "openjdk@21", "openjdk@17", "openjdk"])

    static func finder(homebrew: [String]) -> String {
        let homes = homebrew.flatMap { ["/opt/homebrew/opt/\($0)", "/usr/local/opt/\($0)"] }.joined(separator: " ")
        return "if ! java -version >/dev/null 2>&1; then for h in \(homes); do if [ -x \"$h/bin/java\" ]; then export PATH=\"$h/bin:$PATH\" JAVA_HOME=\"$h/libexec/openjdk.jdk/Contents/Home\"; [ -d \"$JAVA_HOME\" ] || export JAVA_HOME=\"$h\"; break; fi; done; fi"
    }
}
