import Testing
@testable import Databases

@Suite struct SQLGuardTests {
    @Test func letsOneReadingStatementThrough() {
        for engine in [SQLConnection.Engine.postgres, .mysql, .mssql, .clickhouse] {
            #expect(SQLGuard.refusal("SELECT * FROM orders WHERE status = 'paid';", engine: engine) == nil)
            #expect(SQLGuard.refusal("-- recent\nWITH r AS (SELECT 1) SELECT * FROM r", engine: engine) == nil)
        }
        #expect(SQLGuard.refusal("EXPLAIN ANALYZE SELECT 1", engine: .postgres) == nil)
        #expect(SQLGuard.refusal("SELECT 'a;b', \"c;d\" FROM t", engine: .postgres) == nil)
        #expect(SQLGuard.refusal("SELECT $$a;b$$, $x$;$x$", engine: .postgres) == nil)
        #expect(SQLGuard.refusal("SELECT 1 /* ; */", engine: .postgres) == nil)
    }

    /// The ways out that worked on PostgreSQL and MySQL before (2026-12-08).
    @Test func refusesWhatWouldLeaveTheReadOnlyTransaction() {
        #expect(SQLGuard.refusal("BEGIN READ WRITE; DELETE FROM orders WHERE id = 4; COMMIT", engine: .postgres) != nil)
        #expect(SQLGuard.refusal("SET SESSION TRANSACTION READ WRITE; DELETE FROM orders WHERE id = 2", engine: .mysql) != nil)
        #expect(SQLGuard.refusal("START TRANSACTION READ WRITE; DELETE FROM orders; COMMIT", engine: .mysql) != nil)
        #expect(SQLGuard.refusal("COMMIT", engine: .postgres) != nil)
        #expect(SQLGuard.refusal("set default_transaction_read_only = off", engine: .postgres) != nil)
        #expect(SQLGuard.refusal("SELECT 1; SELECT 2", engine: .postgres) != nil)
    }

    /// Where the engines read text differently, the guard sees more statements than the engine, never fewer.
    @Test func errsTowardsMoreStatements() {
        // PostgreSQL: a backslash escapes nothing, so the string ends at the second quote.
        #expect(SQLGuard.refusal(#"SELECT 'a\'; DELETE FROM t; --'"#, engine: .postgres) != nil)
        // PostgreSQL: # is an operator, not a comment.
        #expect(SQLGuard.refusal("SELECT 1 # 2; DELETE FROM t", engine: .postgres) != nil)
        // MySQL: $$ is a name, not a quote.
        #expect(SQLGuard.refusal("SELECT 1 AS $$; DELETE FROM t; SELECT 1 AS $$", engine: .mysql) != nil)
        // MySQL runs what is in /*! … */.
        #expect(SQLGuard.refusal("SELECT 1 /*!; DELETE FROM t */", engine: .mysql) != nil)
    }

    @Test func sqlServerRefusesWhatCouldEndItsTransaction() {
        #expect(SQLGuard.refusal("DELETE FROM orders WHERE id = 1; COMMIT", engine: .mssql) != nil)
        #expect(SQLGuard.refusal("DELETE FROM orders WHERE id = 1 COMMIT TRAN", engine: .mssql) != nil)
        #expect(SQLGuard.refusal("EXEC('COMMIT')", engine: .mssql) != nil)
        #expect(SQLGuard.refusal("exec sp_executesql N'DELETE FROM t; COMMIT'", engine: .mssql) != nil)
        #expect(SQLGuard.refusal("EXECUTE dbo.cleanup", engine: .mssql) != nil)
        #expect(SQLGuard.refusal("SELECT 'committed' AS state", engine: .mssql) == nil)
        #expect(SQLGuard.refusal("SELECT * FROM t -- COMMIT", engine: .mssql) == nil)
    }

    @Test func splitsStatements() {
        #expect(SQLGuard.statements("SELECT 1; ; -- nothing\n SELECT 'x;y';") == ["SELECT 1", "-- nothing\n SELECT 'x;y'"])
        #expect(SQLGuard.statements("SELECT 'it''s; fine'") == ["SELECT 'it''s; fine'"])
    }
}
