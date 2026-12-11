import Foundation
@testable import Running
import Testing

@Suite struct ContainerTasksTests {
    /// Crypto.API's case: built from the repository's root for amd64, through Rosetta on Apple silicon.
    var crypto: ContainerRun {
        var run = ContainerRun(label: "crypto-api")
        run.dockerfile = "${workspaceFolder}/src/Domains/SerialDomain/Services/Crypto.API/Dockerfile"
        run.context = "${workspaceFolder}"
        run.image = "crypto-api"
        run.platform = "linux/amd64"
        run.containerName = "crypto-api"
        run.ports = [.init(host: 8080, container: 8080), .init(host: 8081, container: 8081)]
        run.environment = ["GOMEMLIMIT": "512MiB"]
        run.dockerHost = "unix://${env:HOME}/.ai-studio/lima/docker/sock/docker.sock"
        return run
    }

    @Test func aRunIsKeptAsVSCodesBuildAndRunTasksAndReadBack() throws {
        let text = try crypto.saved(into: nil)
        let tasks = ContainerRun.taskList(text)
        #expect(tasks.map { $0["type"] as? String } == ["docker-build", "docker-run"])
        #expect(tasks[1]["dependsOn"] as? [String] == ["crypto-api: build"])
        #expect((tasks[0]["dockerBuild"] as? [String: Any])?["customOptions"] as? String == "--platform linux/amd64", "a CPU isn't VS Code's platform")
        let ports = (tasks[1]["dockerRun"] as? [String: Any])?["ports"] as? [[String: Any]]
        #expect(ports?.first?["containerPort"] as? Int == 8080)
        #expect(ContainerRun.all(in: text) == [crypto])
    }

    @Test func savingKeepsOtherTasksAndReplacesItsOwnInPlace() throws {
        let before = """
        {
          // a comment VS Code allows
          "version": "2.0.0",
          "tasks": [
            { "label": "lint", "type": "shell", "command": "make lint" },
            { "label": "old: build", "type": "docker-build", "dockerBuild": { "context": ".", "tag": "old" } },
            { "label": "old", "type": "docker-run", "dependsOn": ["old: build"], "dockerRun": { "image": "old" } },
            { "label": "test", "type": "shell", "command": "make test" },
          ]
        }
        """
        let after = try crypto.saved(into: before, replacing: "old")
        #expect(ContainerRun.taskList(after).compactMap { $0["label"] as? String } == ["lint", "crypto-api: build", "crypto-api", "test"])
        let gone = try ContainerRun.removed("crypto-api", from: after)
        #expect(ContainerRun.taskList(gone).compactMap { $0["label"] as? String } == ["lint", "test"])
    }

    @Test func theTasksRunAsDockerCommandLines() throws {
        let configurations = VSCodeTasks.parse(try crypto.saved(into: nil), workspace: "/src/shine")
        let run = try #require(configurations.first { $0.name == "crypto-api" })
        #expect(run.steps.count == 2, "the build first")
        #expect(run.steps[0].command == "docker build -f /src/shine/src/Domains/SerialDomain/Services/Crypto.API/Dockerfile -t crypto-api --platform linux/amd64 /src/shine")
        #expect(run.steps[1].command == "{ docker rm -f crypto-api >/dev/null 2>&1 || true; } && docker run --init --rm --name crypto-api -p 8080:8080 -p 8081:8081 -e GOMEMLIMIT=512MiB --platform linux/amd64 crypto-api")
        #expect(run.script.contains(#"export DOCKER_HOST="unix://${HOME}/.ai-studio/lima/docker/sock/docker.sock""#), "the shell fills in HOME")
    }

    @Test func vsCodesOwnFormsAreReadToo() {
        let text = """
        { "version": "2.0.0", "tasks": [
          { "label": "web", "type": "docker-run", "dockerRun": {
              "image": "nginx:1.29", "env": [{ "name": "A", "value": "1" }], "remove": false,
              "ports": [{ "containerPort": 80, "hostPort": 8088 }, { "containerPort": 53, "protocol": "udp" }],
              "volumes": [{ "localPath": "${workspaceFolder}/site", "containerPath": "/usr/share/nginx/html", "permissions": "ro" }],
              "extraHosts": [{ "hostname": "db", "ip": "10.0.0.5" }],
              "customOptions": "--platform=linux/arm64 --cpus 2" } }
        ] }
        """
        let run = ContainerRun.all(in: text)[0]
        #expect(!run.builds && run.image == "nginx:1.29" && run.environment == ["A": "1"])
        #expect(run.ports == [.init(host: 8088, container: 80), .init(host: nil, container: 53, udp: true)])
        #expect(run.platform == "linux/arm64" && run.runOptions == "--cpus 2")
        let command = VSCodeTasks.parse(text, workspace: "/w")[0].command
        #expect(command == "docker run --init -p 8088:80 -p 53/udp -e A=1 -v /w/site:/usr/share/nginx/html:ro --add-host db:10.0.0.5 --platform=linux/arm64 --cpus 2 nginx:1.29")
    }

    @Test func aDockerfileOffersTheLastStagesPorts() {
        let dockerfile = "FROM golang AS builder\nEXPOSE 9999\nFROM runtime\nEXPOSE 8040 8041/udp\nCMD [\"./app\"]\n"
        #expect(ContainerRun.exposedPorts(inDockerfile: dockerfile) == [.init(host: 8040, container: 8040), .init(host: 8041, container: 8041, udp: true)])
    }
}
