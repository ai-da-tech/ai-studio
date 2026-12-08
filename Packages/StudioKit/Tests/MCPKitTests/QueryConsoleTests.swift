import AgentKit
import Foundation
import MCP
import Store
@testable import MCPKit
import Testing

@Test func rowsALineEachBecomeATableInTheirOrder() throws {
    let text = """
    {"id":1,"name":"Ann","city":"Riga","j":{"a":[1,"}"]},"n":1.5}
    {"id":2,"name":"Bob \\"B\\"\\n","city":null,"j":null,"n":2}
    """
    let table = try #require(QueryTable.parse(text))
    #expect(table.columns == ["id", "name", "city", "j", "n"])
    #expect(table.rows == [["1", "Ann", "Riga", #"{"a":[1,"}"]}"#, "1.5"], ["2", "Bob \"B\"\n", nil, nil, "2"]])
}

@Test func anArrayOfRowsIsATableToo() throws {
    let table = try #require(QueryTable.parse(#"[{"b":true,"a":"x"}, {"c":3}]"#))
    #expect(table.columns == ["b", "a", "c"])
    #expect(table.rows == [["true", "x", nil], [nil, nil, "3"]])
}

@Test func whatIsNotRowsIsNotATable() {
    #expect(QueryTable.parse("") == nil)
    #expect(QueryTable.parse("error processing request: unable to execute query") == nil)
    #expect(QueryTable.parse("{\"a\":1}\nnot json") == nil)
    #expect(QueryTable.parse("[1,2]") == nil)
}

@Test func statementsThatOnlyReadAreTold() {
    #expect(SQLStatement.onlyReads("select 1"))
    #expect(SQLStatement.onlyReads("  -- a note\n/* more */ SELECT * FROM people"))
    #expect(SQLStatement.onlyReads("with t as (select 1) select * from t"))
    #expect(SQLStatement.onlyReads("explain select 1"))
    #expect(!SQLStatement.onlyReads("with t as (select 1) delete from people"))
    #expect(!SQLStatement.onlyReads("update people set city = 'Oslo'"))
    #expect(!SQLStatement.onlyReads("drop table people"))
    #expect(!SQLStatement.onlyReads(""))
}

@Test func aQueryToolIsKnownByItsOneStringArgument() {
    let connection = MCPConnection(config: MCPServerConfig(name: "db", transport: .stdio(command: "x", args: [], env: [:])))
    let tool = { (schema: Value) in
        MCPTool(MCP.Tool(name: "t", description: nil, inputSchema: schema), server: "db", name: "db_t", connection: connection)
    }
    let sql = tool(["type": "object", "properties": ["sql": ["type": "string"]], "required": ["sql"]])
    #expect(sql.queryArgument == "sql")
    #expect(sql.server == "db")
    #expect(sql.nameOnServer == "t")
    #expect(tool(["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]]).queryArgument == "query")
    #expect(tool(["type": "object", "properties": ["sql": ["type": "string"], "db": ["type": "string"]], "required": ["sql", "db"]]).queryArgument == nil)
    #expect(tool(["type": "object", "properties": ["table": ["type": "string"]], "required": ["table"]]).queryArgument == nil)
    #expect(tool(["type": "object"]).queryArgument == nil)
    let search = MCPTool(MCP.Tool(name: "confluence_search", description: nil,
                                  inputSchema: ["type": "object", "properties": ["query": ["type": "string"]], "required": ["query"]]),
                         server: "atlassian", name: "atlassian_confluence_search", connection: connection)
    #expect(search.queryArgument == nil)
}
