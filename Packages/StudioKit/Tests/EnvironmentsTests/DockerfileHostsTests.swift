@testable import Environments
import Foundation
import Testing

@Suite struct DockerfileHostsTests {
    @Test func apkBringsAlpinesMirrorsAndAddressesTheirHosts() {
        let dockerfile = """
        FROM golang:1.26-alpine AS builder
        # Fetched from https://commented.example.com: not an instruction.
        RUN apk add --no-cache ffmpeg
        RUN pip install --no-cache-dir torch==2.4.1 --index-url https://download.pytorch.org/whl/cpu
        RUN git clone --depth 1 --branch "$AWG" https://github.com/amnezia-vpn/amneziawg-go /awg-go \\
            && curl -fsSL http://Mirror.Example.org:8080/file.tgz -o /tmp/f
        ADD https://${MIRROR}/x.tgz /tmp/
        HEALTHCHECK CMD python -c "import urllib.request; urllib.request.urlopen('http://127.0.0.1:8030/health')"
        RUN curl http://localhost:9000/ && curl http://host.docker.internal:11434/
        """
        #expect(DockerfileHosts.hosts(in: dockerfile) == [
            "cdn.alpinelinux.org:443", "dl-cdn.alpinelinux.org:443", "**.pytorch.org:443", "github.com:443", "**.example.org:8080",
        ])
    }

    @Test func aptGoesToItsStagesDistributionOverPlainHTTP() {
        let debian = """
        FROM python:3.12-slim AS builder
        RUN apt-get update && apt-get install -y --no-install-recommends build-essential
        RUN pip install -r requirements.txt
        """
        #expect(DockerfileHosts.hosts(in: debian) == ["deb.debian.org:80", "security.debian.org:80"])
        let ubuntu = """
        FROM --platform=linux/arm64 ubuntu:24.04
        RUN apt -y update
        """
        #expect(DockerfileHosts.hosts(in: ubuntu) == ["archive.ubuntu.com:80", "security.ubuntu.com:80", "ports.ubuntu.com:80"])
        #expect(DockerfileHosts.hosts(in: "FROM golang:1.26-alpine\nRUN go mod download\n").isEmpty)
    }

    @Test func aNamedHostBringsItsWholeDomain() {
        #expect(DockerfileHosts.domain(of: "download.pytorch.org") == "**.pytorch.org")
        #expect(DockerfileHosts.domain(of: "github.com") == "github.com")
        #expect(DockerfileHosts.domain(of: "files.example.co.uk") == "**.example.co.uk")
        #expect(DockerfileHosts.domain(of: "example.co.uk") == "example.co.uk")
        #expect(DockerfileHosts.domain(of: "a.b.example.io") == "**.example.io")
    }

    @Test func runsThatBuildImagesAreTold() {
        #expect(DockerfileHosts.builds("docker compose -p x -f a.yml -f b.yml --profile debug rm -sf iam && docker compose -p x -f a.yml --profile debug up -d --build && docker compose rm -sf openvpn"))
        #expect(DockerfileHosts.builds("docker-compose build api"))
        #expect(DockerfileHosts.builds("docker build -t app ."))
        #expect(DockerfileHosts.builds("docker buildx build --platform linux/arm64 ."))
        #expect(!DockerfileHosts.builds("docker compose up -d"))
        #expect(!DockerfileHosts.builds("docker compose -p x down"))
        #expect(!DockerfileHosts.builds("go build ./..."))
    }

    @Test func theUsersBlockedHostsCoverByNameOrDomain() {
        #expect(DockerfileHosts.matches("download.pytorch.org", "*.pytorch.org"))
        #expect(DockerfileHosts.matches("pytorch.org", "*.pytorch.org"))
        #expect(DockerfileHosts.matches("github.com", "github.com:443"))
        #expect(!DockerfileHosts.matches("notgithub.com", "github.com"))
        #expect(!DockerfileHosts.matches("evilpytorch.org", "*.pytorch.org"))
    }
}

@Suite struct ForeignPlatformsTests {
    @Test func composeAndDockerfilesNameTheirPlatforms() {
        let compose = """
        services:
          deepface:
            platform: linux/amd64
          other:
            platform: "linux/arm64"
          legacy:
            platform: 'linux/x86_64'
        """
        #expect(ForeignPlatforms.named(in: compose) == ["amd64"])
        #expect(ForeignPlatforms.named(in: "FROM --platform=linux/riscv64 debian\nRUN docker build --platform linux/386 .") == ["riscv64", "386"])
        #expect(ForeignPlatforms.named(in: "FROM --platform=$BUILDPLATFORM golang").isEmpty)
    }

    @Test func theScriptInstallsOnlyWhatIsMissing() {
        let script = ForeignPlatforms.script(for: ["amd64", "386"])
        #expect(script.contains(#"if [ -e "$f/qemu-x86_64" ] && [ -e "$f/qemu-i386" ]; then exit 0; fi"#))
        #expect(script.contains("tonistiigi/binfmt --install amd64,386"))
        #expect(ForeignPlatforms.usesDocker("cd x && docker compose up -d"))
        #expect(!ForeignPlatforms.usesDocker("go run ./cmd/dockerd-helper"))
    }
}
