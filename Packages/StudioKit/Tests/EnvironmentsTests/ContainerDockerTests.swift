@testable import Environments
import Foundation
import Store
import Testing

@Suite struct ContainerDockerTests {
    @Test func theImageBringsDockerOnlyWhenAsked() {
        let plain = ContainerImage.dockerfile(kits: [])
        #expect(!plain.contains("ai-studio-docker"))
        let file = ContainerImage.dockerfile(kits: [], docker: true)
        #expect(file.contains("FROM docker.io/library/docker:dind AS ai-studio-docker"))
        #expect(file.contains("COPY --from=ai-studio-docker /usr/local/libexec/docker/cli-plugins/ /usr/local/libexec/docker/cli-plugins/"))
        #expect(file.contains("usermod -aG docker agent"))
        // Before the image's user changes to the agent, and the engine started with the container.
        let final = file.components(separatedBy: "FROM ai-studio-base AS ai-studio\n").last ?? ""
        #expect(final.range(of: "COPY --chmod=755 <<'EOF' /usr/local/bin/ai-studio-docker\n#!/bin/sh\n")!.lowerBound < final.range(of: "USER agent")!.lowerBound)
        #expect(file.contains("mount -o remount,rw /proc/sys"))
        #expect(file.hasSuffix("CMD [\"sh\", \"-c\", \"sudo -E /usr/local/bin/ai-studio-docker; exec sleep infinity\"]\n"))
        #expect(ContainerImage.tag(kits: []) != ContainerImage.tag(kits: [], docker: true))
    }

    @Test func dockerInsideGetsEveryCapabilityAndRosetta() {
        let project = Project(name: "a", repositories: [], environment: .container(image: ""))
        let container = ProjectContainer(project: project)
        let arguments = container.runArguments(image: "img", folders: [], defaults: SandboxDefaults(), docker: true, rosetta: true)
        #expect(arguments.joined(separator: " ").contains("--cap-add ALL --rosetta"))
        #expect(!container.runArguments(image: "img", folders: [], defaults: SandboxDefaults(), docker: true, rosetta: false).contains("--rosetta"))
        #expect(!container.runArguments(image: "img", folders: [], defaults: SandboxDefaults()).contains("--cap-add"))
    }

    @Test func composeNamesAreTheServicesTheirContainersAndAliases() {
        let compose = """
        name: app
        x-common: &common
          restart: unless-stopped
        services:
          iam:
            <<: *common
            build:
              context: ./iam   # the service
            depends_on:
              deepface:
                condition: service_started
            networks:
              backend:
                aliases:
                  - iam-api
                  - "users"
          "deepface":
            container_name: face_db
            hostname: face
            networks:
              backend:
                aliases: [faces, "vision"]
          # web:
          gateway:
            image: nginx
            ports: ["8080:80"]
        networks:
          backend: {}
        volumes:
          data:
        """
        #expect(ContainerDocker.names(inCompose: compose) == ["iam", "iam-api", "users", "deepface", "face_db", "face", "faces", "vision", "gateway"])
        #expect(ContainerDocker.names(inCompose: "version: '3'\n") == [])
    }

    @Test func theScriptKeepsTheConfigAndLeavesServicesOffTheProxy() throws {
        let script = ContainerDocker.script(names: ["iam", "deepface"])
        #expect(script.hasPrefix("command -v docker >/dev/null 2>&1 || exit 3\n"))
        #expect(script.contains("sudo -E /usr/local/bin/ai-studio-docker"))
        #expect(script.contains(#"+ ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "iam", "deepface"]"#))

        // Run as it is, the proxy written over a config with a login kept.
        let home = URL.temporaryDirectory.appending(path: "ais-docker-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: home.appending(path: ".docker"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try #"{"auths": {"ghcr.io": {}}}"#.write(to: home.appending(path: ".docker/config.json"), atomically: true, encoding: .utf8)
        let python = script.components(separatedBy: "\n").drop { !$0.hasPrefix("mkdir") }.joined(separator: "\n")
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", python]
        process.environment = ["HOME": home.path(percentEncoded: false), "PATH": "/usr/bin:/bin",
                               "HTTP_PROXY": "http://192.168.64.1:47100", "HTTPS_PROXY": "http://192.168.64.1:47100", "NO_PROXY": "localhost,127.0.0.1,192.168.64.1"]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        let config = try JSONSerialization.jsonObject(with: Data(contentsOf: home.appending(path: ".docker/config.json"))) as? [String: Any]
        #expect((config?["auths"] as? [String: Any])?["ghcr.io"] != nil)
        let proxy = ((config?["proxies"] as? [String: Any])?["default"] as? [String: String]) ?? [:]
        #expect(proxy["httpsProxy"] == "http://192.168.64.1:47100")
        #expect(proxy["noProxy"] == "localhost,127.0.0.1,192.168.64.1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,iam,deepface")
    }
}

@Suite struct SandboxDevicesTests {
    @Test func composeDevicesAreFoundAndMadeWhenMissing() {
        let compose = """
        services:
          admin:
            cap_add: [NET_ADMIN]
            devices:
              - /dev/net/tun:/dev/net/tun
          files:
            # devices: [/dev/fuse]
            image: alpine
        """
        #expect(SandboxDevices.named(in: compose) == ["/dev/net/tun"])
        #expect(SandboxDevices.named(in: "devices: [\"/dev/fuse\"]\n") == ["/dev/fuse"])
        #expect(SandboxDevices.script(for: ["/dev/net/tun"]) == "[ -e /dev/net/tun ] || { sudo mkdir -p /dev/net && sudo mknod -m 666 /dev/net/tun c 10 200; }")
        #expect(SandboxDevices.script(for: []) == "")
    }
}
