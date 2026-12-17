@testable import Running
import Testing

@Suite struct DockerCommandsTests {
    @Test func dockerIsFoundAsACommandWord() {
        let uses = [
            "docker ps",
            "docker compose up --build",
            "docker-compose up -d",
            "cd app && docker compose up",
            "make build; docker build .",
            "/usr/local/bin/docker run --rm alpine",
            "FOO=1 docker run alpine",
            "exec docker compose up",
            "time docker build .",
            "env DOCKER_BUILDKIT=1 docker build .",
            "echo hi | docker run -i alpine cat",
            "if docker info; then echo up; fi",
            "ids=$(docker ps -q)",
            "echo \"$(docker ps -q)\"",
            "echo `docker ps`",
            "(docker ps)",
            "sh -c 'docker compose up'",
            "bash -lc \"cd x && docker-compose up\"",
            "docker\\\n  compose up",
        ]
        for script in uses { #expect(DockerScript.uses(script), "\(script)") }
    }

    @Test func dockerInsideAnotherWordOrAnArgumentIsNotUse() {
        let notUses = [
            "mydocker ps",
            "docker-machine ls",
            "docker_run.sh",
            "./docker.sh up",
            "echo docker ps",
            "echo \"docker compose up\"",
            "echo 'docker ps'",
            "# docker ps",
            "ls dockerfiles",
            "npm run docker",
            "git commit -m 'docker compose fix'",
            "cat docker-compose.yml",
            "nodocker",
            "sudo docker ps",
            "go run ./cmd/docker",
        ]
        for script in notUses { #expect(!DockerScript.uses(script), "\(script)") }
    }

    @Test func aCommentAfterACommandIsSkipped() {
        #expect(DockerScript.uses("ls # then docker ps") == false)
        #expect(DockerScript.uses("ls\n# comment\ndocker ps"))
    }

    @Test func flagsOfTheCommandItselfAreRead() throws {
        let host = try #require(DockerScript.analyze("docker -H unix:///tmp/a.sock ps").invocations.first)
        #expect(host.host == .value("unix:///tmp/a.sock"))
        let glued = try #require(DockerScript.analyze("docker -Hunix:///tmp/b.sock ps").invocations.first)
        #expect(glued.host == .value("unix:///tmp/b.sock"))
        let long = try #require(DockerScript.analyze("docker --host=unix:///tmp/c.sock ps").invocations.first)
        #expect(long.host == .value("unix:///tmp/c.sock"))
        let longSpace = try #require(DockerScript.analyze("docker --host unix:///tmp/d.sock ps").invocations.first)
        #expect(longSpace.host == .value("unix:///tmp/d.sock"))
        let context = try #require(DockerScript.analyze("docker --context colima-dev compose up").invocations.first)
        #expect(context.context == .value("colima-dev"))
        let short = try #require(DockerScript.analyze("docker -c other ps").invocations.first)
        #expect(short.context == .value("other"))
        let compose = try #require(DockerScript.analyze("docker-compose -f a.yml -p x --context k up").invocations.first)
        #expect(compose.context == .value("k"))
        // After the subcommand, a flag belongs to the subcommand.
        let after = try #require(DockerScript.analyze("docker run -c 512 alpine").invocations.first)
        #expect(after.context == nil)
        let dynamic = try #require(DockerScript.analyze("docker -H \"$ENGINE\" ps").invocations.first)
        #expect(dynamic.host == .dynamic)
    }

    @Test func variablesTheScriptSetsAreTracked() throws {
        let inline = try #require(DockerScript.analyze("DOCKER_HOST=unix:///tmp/x.sock docker ps").invocations.first)
        #expect(inline.environment["DOCKER_HOST"] == .value("unix:///tmp/x.sock"))
        let exported = DockerScript.analyze("export DOCKER_HOST=unix:///tmp/y.sock\ndocker ps\nunset DOCKER_HOST\ndocker ps")
        #expect(exported.invocations.map { $0.environment["DOCKER_HOST"] } == [.value("unix:///tmp/y.sock"), .value("")])
        let plain = DockerScript.analyze("DOCKER_CONTEXT=dev; docker ps")
        #expect(plain.invocations.first?.environment["DOCKER_CONTEXT"] == .value("dev"))
        // Inline only for its own command.
        let once = DockerScript.analyze("DOCKER_HOST=unix:///tmp/z.sock docker ps; docker ps")
        #expect(once.invocations.map { $0.environment["DOCKER_HOST"] } == [.value("unix:///tmp/z.sock"), nil])
        let viaEnv = try #require(DockerScript.analyze("env DOCKER_HOST=unix:///tmp/e.sock docker ps").invocations.first)
        #expect(viaEnv.environment["DOCKER_HOST"] == .value("unix:///tmp/e.sock"))
        let expanded = try #require(DockerScript.analyze("DOCKER_HOST=$ENGINE docker ps").invocations.first)
        #expect(expanded.environment["DOCKER_HOST"] == .dynamic)
        let nested = try #require(DockerScript.analyze("DOCKER_HOST=unix:///tmp/n.sock sh -c 'docker ps'").invocations.first)
        #expect(nested.environment["DOCKER_HOST"] == .value("unix:///tmp/n.sock"))
    }

    @Test func commandsThatNeverReachTheEngineAreTold() {
        func needs(_ script: String) -> Bool? { DockerScript.analyze(script).invocations.first?.needsEngine }
        #expect(needs("docker ps") == true)
        #expect(needs("docker compose up") == true)
        #expect(needs("docker compose -f a.yml up") == true)
        #expect(needs("docker-compose up") == true)
        #expect(needs("docker --version") == false)
        #expect(needs("docker login ghcr.io") == false)
        #expect(needs("docker context ls") == false)
        #expect(needs("docker compose config") == false)
        #expect(needs("docker compose version") == false)
        #expect(needs("docker-compose config") == false)
    }

    @Test func aScriptThatManagesTheEngineItselfIsTold() {
        #expect(DockerScript.analyze("colima start && docker compose up").managesEngine)
        #expect(DockerScript.analyze("docker context use colima-dev\ndocker ps").managesEngine)
        #expect(!DockerScript.analyze("docker context ls\ndocker ps").managesEngine)
        #expect(!DockerScript.analyze("docker ps").managesEngine)
    }
}
