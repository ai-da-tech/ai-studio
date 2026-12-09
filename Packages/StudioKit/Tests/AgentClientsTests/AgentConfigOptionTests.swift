import AgentKit
import Foundation
import Testing
@testable import AgentClients

struct AgentConfigOptionTests {
    @Test func selectOptionsAreReadFlatOrGroupedAndBooleansLeftOut() throws {
        let list = try JSONValue(json: Data("""
        [{"id": "model", "name": "Model", "category": "model", "type": "select", "currentValue": "sonnet",
          "options": [{"group": "recommended", "name": "Recommended", "options": [{"value": "sonnet", "name": "Sonnet"}]},
                      {"group": "more", "name": "More", "options": [{"value": "opus", "name": "Opus", "description": "Deepest"}]}]},
         {"id": "effort", "name": "Thinking", "category": "thought_level", "type": "select", "currentValue": "high",
          "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]},
         {"id": "fast", "name": "Fast", "type": "boolean", "currentValue": false}]
        """.utf8))
        let options = AgentConfigOption.parse(list)
        #expect(options.map(\.id) == ["model", "effort"])
        #expect(options[0].choices.map(\.value) == ["sonnet", "opus"])
        #expect(options[0].choices.map(\.group) == ["Recommended", "More"])
        #expect(options[0].currentName == "Sonnet")
        #expect(options[1].category == "thought_level")
        #expect(options[1].choices.map(\.name) == ["Low", "High"])
    }

    @Test func modesStandInWhereThereAreNoConfigOptions() throws {
        let modes = try JSONValue(json: Data("""
        {"currentModeId": "default", "availableModes": [{"id": "default", "name": "Default"}, {"id": "plan", "name": "Plan Mode"}]}
        """.utf8))
        let option = try #require(AgentConfigOption.modes(modes))
        #expect(option.id == AgentConfigOption.modesID)
        #expect(option.currentName == "Default")
        #expect(option.choices.map(\.value) == ["default", "plan"])
        #expect(AgentConfigOption.modes(nil) == nil)
    }
}
