import Foundation
@testable import Databases
import Testing

/// Indexes, validation rules and plans as a sharded cluster gives them, without a server.
struct MongoInsightTests {
    @Test func indexUsageAndSizeAddUpOverShards() {
        let listed: [BSON.Document] = [
            ["v": .int32(2), "key": .document(["_id": .int32(1)]), "name": .string("_id_")],
            ["v": .int32(2), "key": .document(["AreaId": .int32(1), "SkuId": .int32(1)]), "name": .string("AreaId_1_SkuId_1"), "unique": .bool(true)],
            ["v": .int32(2), "key": .document(["title": .string("text")]), "name": .string("title_text"), "buildUUID": .string("x")],
        ]
        let usage: [BSON.Document] = [
            ["name": .string("AreaId_1_SkuId_1"), "shard": .string("s0"), "accesses": .document(["ops": .int64(100), "since": .date(1_764_000_000_000)])],
            ["name": .string("AreaId_1_SkuId_1"), "shard": .string("s1"), "accesses": .document(["ops": .int64(23), "since": .date(1_763_000_000_000)])],
        ]
        let storage: [BSON.Document] = [
            ["shard": .string("s0"), "storageStats": .document(["indexSizes": .document(["_id_": .int32(4096), "AreaId_1_SkuId_1": .int64(10_000)])])],
            ["shard": .string("s1"), "storageStats": .document(["indexSizes": .document(["_id_": .int32(4096), "AreaId_1_SkuId_1": .int64(5_000)])])],
        ]
        let indexes = MongoSession.indexes(listed, usage: usage, storage: storage, building: [])
        #expect(indexes[1].ops == 123)
        #expect(indexes[1].since == BSON.isoDate(1_763_000_000_000))
        #expect(indexes[1].size == 15_000)
        #expect(indexes[0].size == 8192)
        #expect(indexes[0].ops == nil)
        #expect(indexes[1].fields == [.init(field: "AreaId", kind: "1"), .init(field: "SkuId", kind: "1")])
        #expect(indexes[1].type == "regular")
        #expect(indexes[2].type == "text")
        #expect(indexes[2].building)
    }

    @Test func validationRulesByField() throws {
        let validator = """
        { $jsonSchema: { bsonType: 'object', required: ['name', 'address'], properties: {
            name: { bsonType: 'string', minLength: 1 },
            age: { bsonType: ['int', 'long'], minimum: 0 },
            status: { enum: ['new', 'done'] },
            address: { bsonType: 'object', required: ['city'], properties: { city: { bsonType: 'string' } } }
        } }, archived: { $ne: true } }
        """
        let parsed = try #require(MongoSession.rules(of: validator))
        #expect(parsed.hasExpression)
        #expect(parsed.rules.map(\.path) == ["name", "age", "status", "address", "address.city"])
        #expect(parsed.rules.map(\.required) == [true, false, false, true, true])
        #expect(parsed.rules[1].types == "int | long")
        #expect(parsed.rules[1].details == ["≥ 0"])
        #expect(parsed.rules[2].details.first?.hasPrefix("enum") == true)
        #expect(MongoSession.rules(of: "")?.rules == nil)
    }

    @Test func shardedFindShowsEachShard() {
        let raw: BSON.Document = [
            "queryPlanner": .document(["winningPlan": .document(["stage": .string("SHARD_MERGE"), "shards": .array([
                .document(["shardName": .string("rs0"), "winningPlan": .document(["stage": .string("FETCH"),
                    "inputStage": .document(["stage": .string("IXSCAN"), "indexName": .string("AreaId_1_SkuId_1")])])]),
                .document(["shardName": .string("rs1"), "winningPlan": .document(["stage": .string("COLLSCAN")])]),
            ])])]),
            "executionStats": .document(["nReturned": .int32(5), "executionTimeMillis": .int32(3), "totalKeysExamined": .int32(5), "totalDocsExamined": .int32(9)]),
        ]
        let plan = MongoExplain.summarize(raw, elapsedMS: 1)
        #expect(plan.tree.first?.stage == "SHARD_MERGE")
        #expect(plan.tree.first?.children.map(\.description) == ["rs0", "rs1"])
        #expect(plan.tree.first?.children.first?.children.first?.stage == "FETCH")
        #expect(plan.tree.first?.children.last?.children.first?.stage == "COLLSCAN")
        #expect(plan.executionStats?.totalDocsExamined == 9)
    }

    @Test func aggregationStagesHaveTheirNames() {
        let raw: BSON.Document = [
            "stages": .array([
                .document(["$cursor": .document(["queryPlanner": .document(["winningPlan": .document(["stage": .string("COLLSCAN")])]),
                                                 "executionStats": .document(["nReturned": .int32(40), "totalDocsExamined": .int32(40)])])]),
                .document(["$group": .document(["_id": .string("$AreaId")]), "nReturned": .int64(3)]),
            ]),
        ]
        let plan = MongoExplain.summarize(raw, elapsedMS: 1)
        #expect(plan.tree.map(\.stage) == ["COLLSCAN", "$group"])
        #expect(plan.tree.last?.details["Returned"] == "3")
        #expect(plan.executionStats?.nReturned == 40)
    }

    @Test func shardedAggregationShowsMergeAndShards() {
        let shardPart: BSON.Document = ["stages": .array([.document(["$cursor": .document(["queryPlanner": .document(["winningPlan": .document(["stage": .string("IXSCAN")])]),
                                                                                         "executionStats": .document(["nReturned": .int32(2), "totalKeysExamined": .int32(2), "executionTimeMillis": .int32(4)])])])])]
        let raw: BSON.Document = [
            "mergeType": .string("mongos"),
            "splitPipeline": .document(["mergerPart": .array([.document(["$mergeCursors": .document([:])])])]),
            "shards": .document(["rs0": .document(shardPart), "rs1": .document(shardPart)]),
        ]
        let plan = MongoExplain.summarize(raw, elapsedMS: 1)
        #expect(plan.tree.map(\.stage) == ["MERGE", "SHARD", "SHARD"])
        #expect(plan.tree[1].children.first?.stage == "IXSCAN")
        #expect(plan.executionStats?.nReturned == 4)
        #expect(plan.executionStats?.executionTimeMillis == 4)
    }
}

@Test func fieldsInArraysCountDocumentsNotElements() {
    let documents: [BSON.Document] = [
        ["entries": .array([.document(["begin": .string("a")]), .document(["begin": .string("b")]), .document(["begin": .string("c")])])],
        ["entries": .array([.document(["begin": .string("d")])])],
        ["other": .int32(1)],
    ]
    let fields = MongoSchema.analyze(documents, indexedPaths: []).fields
    let begin = fields.first { $0.path == "entries.begin" }
    #expect(begin?.count == 4)
    #expect(begin?.probability == MongoSchema.ratio(2, 3))
}

@Test func runningOperationsLeaveOutWaitersLongestFirst() {
    let ops: [BSON.Document] = [
        ["opid": .int32(1), "desc": .string("conn1"), "op": .string("command"), "ns": .string("admin.$cmd"),
         "command": .document(["hello": .int32(1), "topologyVersion": .document([:]), "maxAwaitTimeMS": .int32(10_000)]), "secs_running": .int32(9)],
        ["opid": .int32(2), "desc": .string("ReplBatcher"), "op": .string("none"), "secs_running": .int32(100)],
        ["opid": .string("rs0:3"), "desc": .string("conn7"), "op": .string("query"), "ns": .string("shop.items"), "shard": .string("rs0"),
         "command": .document(["find": .string("items"), "filter": .document(["a": .int32(1)])]), "microsecs_running": .int64(12_000_000), "planSummary": .string("COLLSCAN")],
        ["opid": .int32(4), "desc": .string("conn8"), "op": .string("update"), "ns": .string("shop.items"),
         "command": .document(["update": .string("items")]), "microsecs_running": .int64(300_000)],
        ["opid": .int32(5), "desc": .string("conn9"), "op": .string("command"), "command": .document(["currentOp": .int32(1)])],
    ]
    let rows = MongoSession.operationRows(ops, sharded: true)
    #expect(rows.map(\.id) == ["rs0:3", "4"])
    #expect(rows.first?.seconds == 12)
    #expect(rows.first?.cells.contains("COLLSCAN") == true)
    #expect(rows.first?.text.contains("\n") == false)
}

@Test func replicaSetMembersWithLag() {
    let status: BSON.Document = ["set": .string("rs0"), "members": .array([
        .document(["name": .string("a:27017"), "stateStr": .string("PRIMARY"), "health": .double(1), "optimeDate": .date(1_000_000)]),
        .document(["name": .string("b:27017"), "stateStr": .string("SECONDARY"), "health": .double(1), "optimeDate": .date(997_000), "pingMs": .int32(2)]),
        .document(["name": .string("c:27017"), "stateStr": .string("(not reachable/healthy)"), "health": .double(0)]),
    ])]
    let node = MongoSession.replicaSet(status)
    #expect(node.children.map(\.role) == ["PRIMARY", "SECONDARY", "(not reachable/healthy)"])
    #expect(node.children[1].details.first == "lag 3.0 s")
    #expect(node.children[2].health == .bad)
    #expect(node.health == .bad)
}
