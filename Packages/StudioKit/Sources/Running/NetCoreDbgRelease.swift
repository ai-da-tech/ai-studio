/// The netcoredbg release AI Studio debugs .NET with — on the project's host and inside containers — pinned with
/// the SHA-256 of each archive as taken when the version was pinned.
public enum NetCoreDbgRelease {
    public static let version = "3.2.0-1092"
    public static let archives: [(platform: String, file: String, sha256: String)] = [
        ("Darwin arm64", "netcoredbg-osx-arm64.zip", "f4fa33b3ff874910cc184b4bb3b9c56d0abdf5c6521cee0b144d7c6e4a6e59ea"),
        ("Linux x86_64", "netcoredbg-linux-amd64.tar.gz", "080eb3b2d2152465f599d3b33d1ee6e747794e11cc0a3773ec689f5e5f2c5afa"),
        ("Linux aarch64", "netcoredbg-linux-arm64.tar.gz", "065ff49badec8a695dbea2de6ab6a330c774a191e426a217ab8cc05250627ccb"),
    ]

    /// The release put into containers: 3.2's Linux builds need glibc 2.38, which the .NET 8 and 9 images'
    /// Debian 12 hasn't (2.36), so containers get the last release that runs there.
    public static let containerVersion = "3.1.3-1062"
    static let containerArchives: [(cpu: String, file: String, sha256: String)] = [
        ("amd64", "netcoredbg-linux-amd64.tar.gz", "3814341c028c81ff7eea03ac316ad92e9ad7d705d2a00e3e3df269cdc241c763"),
        ("arm64", "netcoredbg-linux-arm64.tar.gz", "fc9efb691a53932a7fac4b9f67af68ad0c2a4cbe59cb2c1a3c44c64959df2ba4"),
    ]

    /// The container release's Linux archive for a Docker CPU name (`arm64`, `amd64`).
    public static func linux(_ cpu: String) -> (file: String, sha256: String)? {
        containerArchives.first { $0.cpu == cpu }.map { ($0.file, $0.sha256) }
    }
}
