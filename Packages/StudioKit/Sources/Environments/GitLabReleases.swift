import Foundation
import Store

public enum GitLabReleases {
    public static let schedulers: Set<JobScheduler> = [.systemd, .at]

    static func command(_ release: GitLabRelease, execute: Bool) throws -> String {
        guard let url = Bundle.module.url(forResource: "gitlab_release", withExtension: "py"),
              !execute || release.snapshot != nil else { throw HostFailure("Missing release worker or verification.") }
        let worker = try String(contentsOf: url, encoding: .utf8)
        let payload = try JSONEncoder().encode(release).base64EncodedString()
        return "python3 -I -u - \(execute ? "run" : "inspect") \(payload) <<'AI_STUDIO_RELEASE'\n\(worker)\nAI_STUDIO_RELEASE\n"
    }

    public static func inspect(_ release: GitLabRelease, on host: any ProjectHost) async throws -> GitLabRelease {
        let reply = try await host.run(try command(release, execute: false), in: "/", timeout: .seconds(90))
        let line = reply.output.split(separator: "\n").last.map(String.init) ?? ""
        guard !reply.timedOut, reply.status == 0,
              let snapshot = try? JSONDecoder().decode(GitLabRelease.Snapshot.self, from: Data(line.utf8)) else {
            throw HostFailure(line.hasPrefix("Release: ") ? String(line.prefix(240)) : "Cannot verify release. Check SSH, Python 3 and the server profile.")
        }
        guard release.snapshot == nil || release.snapshot == snapshot,
              release.expectedProject == nil || release.expectedProject == snapshot.project,
              release.expectedService == nil || release.expectedService == snapshot.service,
              release.expectedEnvironment == nil || release.expectedEnvironment == snapshot.environment,
              release.previous.isEmpty || release.previous == snapshot.previous else {
            throw HostFailure("Release inputs changed. Verify the current version again.")
        }
        var result = release
        result.previous = snapshot.previous
        result.snapshot = snapshot
        return result
    }

    public static func prepare(_ job: ServerJob, on host: any ProjectHost) async throws -> ServerJob {
        guard let release = job.release else { return job }
        var result = job
        let verified = try await inspect(release, on: host)
        result.release = verified
        result.folder = "~"
        result.deploy = try command(verified, execute: true)
        result.check = ""
        result.rollback = ""
        result.preflight = ""
        return result
    }
}
