import Foundation
import Synchronization
import Testing
@testable import Containers

/// An engine in memory: answers by method and path, keeps what was asked.
final class FakeDocker: DockerTransport {
    let asked = Mutex<[String]>([])
    let creation = Mutex<Data?>(nil)
    let answers: [String: (Int, String)]

    init(_ answers: [String: (Int, String)]) { self.answers = answers }

    func send(_ method: String, _ path: String, body: Data?) async throws -> (status: Int, body: Data) {
        asked.withLock { $0.append("\(method) \(path)") }
        if path.hasPrefix("/containers/create") { creation.withLock { $0 = body } }
        let (status, text) = answers["\(method) \(path)"] ?? (404, #"{"message":"No such thing"}"#)
        return (status, Data(text.utf8))
    }
}

@Suite struct DockerAPITests {
    @Test func listsContainersWithTheirComposeProjectAndPorts() async throws {
        let list = #"""
        [{"Id":"abc123","Names":["/shop-db-1"],"Image":"postgres:17","State":"running","Status":"Up 3 minutes",
          "Labels":{"com.docker.compose.project":"shop","com.docker.compose.service":"db"},
          "Ports":[{"PrivatePort":5432,"PublicPort":5432,"Type":"tcp"},{"PrivatePort":5432,"PublicPort":5432,"Type":"tcp"}]},
         {"Id":"def456","Names":["/scratch"],"Image":"alpine","State":"exited","Status":"Exited (0) 1 hour ago","Labels":{},"Ports":[]}]
        """#
        let api = DockerAPI(transport: FakeDocker(["GET /containers/json?all=1": (200, list)]))
        let containers = try await api.containers()
        #expect(containers.map(\.name) == ["shop-db-1", "scratch"])
        #expect(containers[0].project == "shop" && containers[0].service == "db" && containers[0].isRunning)
        #expect(containers[0].ports == ["5432→5432/tcp"])
        #expect(containers[1].project == nil && !containers[1].isRunning)
    }

    @Test func failuresCarryTheEnginesMessage() async {
        let api = DockerAPI(transport: FakeDocker(["POST /containers/x/start": (500, #"{"message":"port is already allocated"}"#)]))
        await #expect { try await api.start("x") } throws: { ($0 as? EngineError)?.message == "port is already allocated" }
    }

    @Test func aPullThatFailsInItsStreamFails() async {
        let api = DockerAPI(transport: FakeDocker(["POST /images/create?fromImage=nope&tag=latest": (200, #"{"status":"Pulling"}"# + "\n" + #"{"error":"pull access denied"}"#)]))
        await #expect { try await api.pull("nope") } throws: { ($0 as? EngineError)?.message == "pull access denied" }
    }

    @Test func readsChunkedAnswersAndMultiplexedLogs() throws {
        let raw = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        let (status, body) = try HTTPResponse.parse(Data(raw.utf8))
        #expect(status == 200 && String(decoding: body, as: UTF8.self) == "hello world")
        var frames = Data([1, 0, 0, 0, 0, 0, 0, 3]) + Data("out".utf8)
        frames += Data([2, 0, 0, 0, 0, 0, 0, 4]) + Data("err\n".utf8)
        #expect(String(decoding: DockerAPI.demultiplexed(frames), as: UTF8.self) == "outerr\n")
        #expect(String(decoding: DockerAPI.demultiplexed(Data("plain tty\n".utf8)), as: UTF8.self) == "plain tty\n")
    }

    @Test func readsPortsPublishedAndOnlyOpenInside() {
        let object: [String: Any] = [
            "Config": ["ExposedPorts": ["80/tcp": [:], "443/tcp": [:]]],
            "HostConfig": ["PortBindings": ["80/tcp": [["HostIp": "", "HostPort": "8080"]]]],
        ]
        #expect(DockerAPI.ports(inspected: object) == [DockerPort(host: 8080, container: 80), DockerPort(host: nil, container: 443)])
    }

    @Test func recreatesWithTheNewPortsAndItsNetworks() throws {
        let object: [String: Any] = [
            "Id": "0123456789abcdef", "Name": "/web",
            "Config": ["Image": "nginx", "Hostname": "0123456789ab", "ExposedPorts": ["80/tcp": [:]], "Labels": ["a": "b"]],
            "HostConfig": ["NetworkMode": "shop_default", "PortBindings": ["80/tcp": [["HostPort": "8080"]]], "Binds": ["data:/data"]],
            "Mounts": [["Type": "volume", "Name": "data", "Destination": "/data", "RW": true],
                       ["Type": "volume", "Name": "f00d", "Destination": "/cache", "RW": true]],
            "NetworkSettings": ["Networks": [
                "shop_default": ["Aliases": ["web", "0123456789ab"]],
                "other": [:],
            ]],
        ]
        let (body, others) = DockerAPI.recreation(of: object, ports: [DockerPort(host: 9090, container: 80), DockerPort(host: 5353, container: 53, kind: "udp")],
                                                imagePorts: [DockerPort(host: nil, container: 443)])
        let host = try #require(body["HostConfig"] as? [String: Any])
        let bindings = try #require(host["PortBindings"] as? [String: [[String: String]]])
        #expect(bindings["80/tcp"]?.first?["HostPort"] == "9090" && bindings["53/udp"]?.first?["HostPort"] == "5353")
        #expect((host["Binds"] as? [String]) == ["data:/data", "f00d:/cache"])
        #expect(body["Hostname"] == nil && (body["Labels"] as? [String: String]) == ["a": "b"])
        #expect((body["ExposedPorts"] as? [String: Any])?.keys.sorted() == ["443/tcp", "53/udp", "80/tcp"])
        let endpoints = try #require((body["NetworkingConfig"] as? [String: Any])?["EndpointsConfig"] as? [String: [String: Any]])
        #expect(Array(endpoints.keys) == ["shop_default"] && (endpoints["shop_default"]?["Aliases"] as? [String]) == ["web"])
        #expect(others.map(\.0) == ["other"])
    }

    @Test func prunesWithTheFiltersDockerCliSends() async throws {
        let api = DockerAPI(transport: FakeDocker([
            "POST /volumes/prune?filters=%7B%22all%22%3A%5B%22true%22%5D%7D": (200, #"{"VolumesDeleted":["a","b"],"SpaceReclaimed":2048}"#),
        ]))
        #expect(try await api.pruneVolumes() == DockerPruned(count: 2, reclaimed: 2048))
    }
}

@Test func containerResourcesUseDeltasAndComposeLabels() throws {
    let stats = DockerAPI.Resources([
        "cpu_stats": ["cpu_usage": ["total_usage": 300.0], "system_cpu_usage": 1000.0, "online_cpus": 4.0] as [String: Any],
        "precpu_stats": ["cpu_usage": ["total_usage": 200.0], "system_cpu_usage": 800.0] as [String: Any],
        "memory_stats": ["usage": Int64(80), "limit": Int64(100)]
    ])
    #expect(stats.cpuPercent == 200)
    #expect(stats.memory == 80)
    #expect(stats.limit == 100)
    #expect(DockerAPI.Resources([:]).cpuPercent == nil)
    let container = try #require(DockerAPI.container(["Id": "app", "Labels": ["com.docker.compose.depends_on": "sql:service_healthy:false,cache:service_started:true"]]))
    #expect(container.dependencies == ["cache", "sql"])
}
