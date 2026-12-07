import Foundation
@testable import Containers
import Testing

@Test func dockerEnginesAreFoundInContextsAndUsualSockets() {
    let home = URL(filePath: "/Users/someone")
    let studio = home.appending(path: ".ai-studio/lima/docker/sock/docker.sock")
    let contexts = """
    {"Current":true,"Description":"colima","DockerEndpoint":"unix:///Users/someone/.colima/default/docker.sock","Name":"colima"}
    {"Current":false,"Description":"","DockerEndpoint":"unix:///Users/someone/.ai-studio/lima/docker/sock/docker.sock","Name":"ai-studio"}
    {"Current":false,"Description":"Docker Desktop","DockerEndpoint":"unix:///Users/someone/.docker/run/docker.sock","Name":"desktop-linux"}
    {"Current":false,"Description":"remote","DockerEndpoint":"ssh://box","Name":"box"}
    """
    let there: Set<String> = ["/Users/someone/.colima/default/docker.sock", "/Users/someone/.orbstack/run/docker.sock"]
    let found = DockerEndpoints.found(contexts: contexts, studio: studio, home: home) { there.contains($0.path(percentEncoded: false)) }
    #expect(found.map(\.name) == ["Colima", "OrbStack", "AI Studio"])
    #expect(found[0].isCurrent && !found[1].isCurrent && found[2].isStudio)
    #expect(DockerEndpoints.found(contexts: nil, studio: studio, home: home) { _ in false }.map(\.name) == ["AI Studio"])
}

@Test func aContainersDetailsAreReadWithoutItsSecrets() {
    let details = DockerAPI.details([
        "State": ["Running": true, "StartedAt": "2026-12-07T10:00:00.123456789Z", "Health": ["Status": "healthy"]],
        "Config": ["Env": ["POSTGRES_PASSWORD=secret", "PATH=/usr/bin"], "Cmd": ["postgres"], "WorkingDir": ""],
        "HostConfig": ["RestartPolicy": ["Name": "unless-stopped"]],
        "Mounts": [["Type": "volume", "Name": "pgdata", "Source": "/var/lib/docker/volumes/pgdata/_data", "Destination": "/var/lib/postgresql/data", "RW": true]],
        "NetworkSettings": ["Networks": ["bridge": ["IPAddress": "172.17.0.2"]]],
    ])
    #expect(details.environment == ["POSTGRES_PASSWORD", "PATH"])
    #expect(details.started != nil && details.health == "healthy" && details.restartPolicy == "unless-stopped" && details.workingDirectory == nil)
    #expect(details.mounts.first?.source == "pgdata" && details.networks.first?.address == "172.17.0.2")
}
