import Foundation
import MCP
@testable import StudioServers
import Testing

private func text(_ result: CallTool.Result) -> String {
    result.content.compactMap { if case .text(let text, _, _) = $0 { text } else { nil } }.joined()
}

@Test func figmaLinksNameTheFileAndTheLayer() {
    #expect(FigmaTools.locate("https://www.figma.com/design/AbC123/Lime-App?node-id=505-371723&t=x")! == ("AbC123", "505:371723"))
    #expect(FigmaTools.locate("figma.com/file/KEY9/Name")! == ("KEY9", nil))
    #expect(FigmaTools.locate("https://www.figma.com/design/MAIN/branch/BR4NCH/Name?node-id=1-2")! == ("BR4NCH", "1:2"))
    #expect(FigmaTools.locate("https://www.figma.com/proto/P1/Flow?node-id=3%3A4")! == ("P1", "3:4"))
    #expect(FigmaTools.locate("AbC123")! == ("AbC123", nil))
    #expect(FigmaTools.locate("https://example.com/x") == nil)
    #expect(FigmaTools.nodeID("505-371723") == "505:371723" && FigmaTools.nodeID("I5:6;7:8") == "I5:6;7:8")
}

/// What Figma's API gives for a frame, as `GET /v1/files/:key/nodes` has it.
nonisolated(unsafe) private let frame: [String: Any] = [
    "id": "505:371723", "name": "Профиль", "type": "FRAME", "absoluteBoundingBox": ["width": 390.0, "height": 844.0],
    "layoutMode": "VERTICAL", "itemSpacing": 16.0, "paddingTop": 24.0, "paddingRight": 24.0, "paddingBottom": 24.0, "paddingLeft": 24.0,
    "fills": [["type": "SOLID", "color": ["r": 1.0, "g": 1.0, "b": 1.0, "a": 1.0]]], "styles": ["fill": "S:bg"], "cornerRadius": 12.0,
    "children": [
        ["id": "505:2", "name": "Title", "type": "TEXT", "characters": "Объекты", "absoluteBoundingBox": ["width": 200.0, "height": 28.0],
         "style": ["fontFamily": "Inter", "fontSize": 20.0, "lineHeightPx": 28.0, "fontWeight": 600.0],
         "fills": [["type": "SOLID", "color": ["r": 0.1, "g": 0.1, "b": 0.1, "a": 1.0]]]],
        ["id": "505:3", "name": "Card", "type": "INSTANCE", "componentId": "C:1", "absoluteBoundingBox": ["width": 342.0, "height": 72.0],
         "effects": [["type": "DROP_SHADOW", "offset": ["x": 0.0, "y": 2.0], "radius": 8.0, "color": ["r": 0.0, "g": 0.0, "b": 0.0, "a": 0.12]]],
         "children": [["id": "I505:3;1:1", "name": "Address", "type": "TEXT", "characters": "ул. Ленина, 1", "style": ["fontFamily": "Inter", "fontSize": 14.0]]]],
        ["id": "505:4", "name": "Hidden", "type": "TEXT", "characters": "секрет", "visible": false],
    ],
]

@Test func aFrameBecomesAnOutlineOfItsLayers() {
    var outline = FigmaTools.Outline(components: ["C:1": ["name": "Object card"]], styles: ["S:bg": ["name": "Surface/Primary"]], limit: 10_000)
    outline.add(frame, depth: 0, levels: 6)
    let lines = outline.text.split(separator: "\n").map(String.init)
    #expect(lines[0] == #"FRAME "Профиль" 505:371723 390×844 · auto layout column gap 16 padding 24 · fill #FFFFFF (Surface/Primary) · radius 12"#)
    #expect(lines[1] == #"  TEXT "Title" 505:2 200×28 · "Объекты" · Inter 20/28 600 · colour #1A1A1A"#)
    #expect(lines[2] == #"  INSTANCE "Card" 505:3 342×72 · instance of Object card · drop shadow 0 2 blur 8 #000000 12%"#)
    #expect(lines[3] == #"    TEXT "Address" I505:3;1:1 · "ул. Ленина, 1" · Inter 14"#)
    #expect(!outline.text.contains("секрет"))
    var shallow = FigmaTools.Outline(components: [:], styles: [:], limit: 10_000)
    shallow.add(frame, depth: 0, levels: 1)
    #expect(shallow.text.hasSuffix("  … 3 layers inside\n"))
    var hits: [String] = []
    FigmaTools.find("ленина", in: frame, frame: nil, hits: &hits)
    #expect(hits == [#"TEXT "Address" I505:3;1:1 — "ул. Ленина, 1" — in "Профиль" 505:371723"#])
}

/// The tools against a stand-in for Figma's API: the outline, a picture downloaded where it says, and errors.
@Test func theToolsReadFigmasAPI() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "figma-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let api = folder.appending(path: "api")
    try FileManager.default.createDirectory(at: api.appending(path: "v1/files/KEY"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: api.appending(path: "v1/images"), withIntermediateDirectories: true)
    let port = Int.random(in: 20_000...40_000)
    try JSONSerialization.data(withJSONObject: ["nodes": ["505:371723": ["document": frame, "components": [:], "styles": [:]]]])
        .write(to: api.appending(path: "v1/files/KEY/nodes"))
    try JSONSerialization.data(withJSONObject: ["err": NSNull(), "images": ["505:371723": "http://127.0.0.1:\(port)/picture.png"]])
        .write(to: api.appending(path: "v1/images/KEY"))
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: api.appending(path: "picture.png"))
    let server = Process()
    server.executableURL = URL(filePath: "/usr/bin/python3")
    server.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1", "--directory", api.path]
    server.standardError = FileHandle.nullDevice
    try server.run()
    defer { server.terminate() }
    try await Task.sleep(for: .seconds(1))

    let tools = FigmaTools(token: "figd_test", base: URL(string: "http://127.0.0.1:\(port)/v1/")!, pictures: folder.appending(path: "pictures"))
    let link = Value.string("https://www.figma.com/design/KEY/Lime?node-id=505-371723")
    #expect(text(await tools.call("figma_node", ["url": link])).hasPrefix(#"FRAME "Профиль" 505:371723"#))
    let picture = text(await tools.call("figma_image", ["url": link]))
    let path = folder.appending(path: "pictures/KEY-505-371723@2x.png").path
    #expect(picture.hasPrefix("505:371723: \(path)"), "\(picture)")
    #expect(FileManager.default.fileExists(atPath: path))
    let missing = await tools.call("figma_comments", ["url": link])
    #expect(missing.isError == true && text(missing).contains("Figma has no such file"))
}
