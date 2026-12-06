import sql from 'mssql';
import { cell, clauses, type ColumnInfo, type Connection, type Engine, type IndexInfo, type Result, type SchemaObjects } from './engine';
import { group } from './postgres';

/** SQL Server and Azure SQL, through mssql (tedious). */
export class SQLServer implements Engine {
  private pool?: sql.ConnectionPool;

  async connect(connection: Connection): Promise<{ version: string }> {
    this.pool = await new sql.ConnectionPool({
      server: connection.host,
      port: connection.port ?? 1433,
      database: connection.database || undefined,
      user: connection.user,
      password: connection.password,
      // One connection, so that a SET reaches the statements after it.
      pool: { max: 1, min: 0 },
      options: { encrypt: connection.ssl ?? false, trustServerCertificate: true, appName: 'AI Studio', useUTC: true },
      requestTimeout: 0
    }).connect();
    const version = await this.pool.request().query<{ v: string }>("SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64)) AS v");
    return { version: `SQL Server ${version.recordset[0]?.v ?? ''}` };
  }

  private get db(): sql.ConnectionPool {
    if (!this.pool) throw new Error('Not connected.');
    return this.pool;
  }

  async tree(): Promise<SchemaObjects[]> {
    const { recordset } = await this.db.request().query<{ s: string; n: string; t: string }>(
      `SELECT TABLE_SCHEMA AS s, TABLE_NAME AS n, TABLE_TYPE AS t FROM INFORMATION_SCHEMA.TABLES
       ORDER BY CASE WHEN TABLE_SCHEMA = 'dbo' THEN 0 ELSE 1 END, TABLE_SCHEMA, TABLE_NAME`
    );
    return group(recordset.map((r) => ({ schema: r.s, name: r.n, kind: r.t === 'VIEW' ? 'view' : 'table' })));
  }

  async columns(schema: string, table: string): Promise<ColumnInfo[]> {
    const { recordset } = await this.db.request().input('s', schema).input('t', table).query<{ n: string; t: string; l: number | null; nl: string; d: string | null; pk: number }>(
      `SELECT c.COLUMN_NAME AS n, c.DATA_TYPE AS t, c.CHARACTER_MAXIMUM_LENGTH AS l, c.IS_NULLABLE AS nl, c.COLUMN_DEFAULT AS d,
              CASE WHEN EXISTS (SELECT 1 FROM INFORMATION_SCHEMA.TABLE_CONSTRAINTS tc
                JOIN INFORMATION_SCHEMA.KEY_COLUMN_USAGE k ON k.CONSTRAINT_NAME = tc.CONSTRAINT_NAME AND k.TABLE_SCHEMA = tc.TABLE_SCHEMA
                WHERE tc.CONSTRAINT_TYPE = 'PRIMARY KEY' AND k.TABLE_SCHEMA = c.TABLE_SCHEMA AND k.TABLE_NAME = c.TABLE_NAME
                  AND k.COLUMN_NAME = c.COLUMN_NAME) THEN 1 ELSE 0 END AS pk
       FROM INFORMATION_SCHEMA.COLUMNS c WHERE c.TABLE_SCHEMA = @s AND c.TABLE_NAME = @t ORDER BY c.ORDINAL_POSITION`
    );
    return recordset.map((r) => ({
      name: r.n,
      type: r.l ? `${r.t}(${r.l === -1 ? 'max' : r.l})` : r.t,
      nullable: r.nl === 'YES',
      default: r.d,
      primaryKey: r.pk === 1
    }));
  }

  async indexes(schema: string, table: string): Promise<IndexInfo[]> {
    const { recordset } = await this.db.request().input('name', `${schema}.${table}`).query<{ n: string; c: string; u: boolean; p: boolean }>(
      `SELECT i.name AS n, STRING_AGG(col.name, ', ') WITHIN GROUP (ORDER BY ic.key_ordinal) AS c, i.is_unique AS u, i.is_primary_key AS p
       FROM sys.indexes i JOIN sys.index_columns ic ON ic.object_id = i.object_id AND ic.index_id = i.index_id
       JOIN sys.columns col ON col.object_id = ic.object_id AND col.column_id = ic.column_id
       WHERE i.object_id = OBJECT_ID(@name) AND i.name IS NOT NULL GROUP BY i.name, i.is_unique, i.is_primary_key ORDER BY i.name`
    );
    return recordset.map((r) => ({ name: r.n, columns: r.c, unique: r.u, primary: r.p }));
  }

  async query(text: string, maxRows: number, signal: AbortSignal): Promise<Result> {
    const started = Date.now();
    const request = this.db.request();
    request.stream = true;
    (request as unknown as { arrayRowMode: boolean }).arrayRowMode = true;
    const onAbort = () => request.cancel();
    signal.addEventListener('abort', onAbort);
    try {
      return await new Promise<Result>((resolve, reject) => {
        let columns: { name: string; type: string }[] = [];
        let rows: (string | null)[][] = [];
        let truncated = false;
        let done = false;
        const finish = (result: Result) => {
          if (!done) {
            done = true;
            resolve(result);
          }
        };
        request.on('recordset', (meta: unknown) => {
          const list = (Array.isArray(meta) ? meta : Object.values(meta as object)) as { name: string; type: { declaration?: string } }[];
          columns = list.map((c) => ({ name: c.name, type: c.type?.declaration ?? '' }));
          rows = [];
        });
        request.on('row', (row: unknown[]) => {
          if (done) return;
          if (rows.length < maxRows) {
            rows.push(row.map(cell));
          } else {
            truncated = true;
            finish({ columns, rows, affected: null, truncated, elapsedMS: Date.now() - started });
            request.cancel();
          }
        });
        request.on('error', (error: Error) => (done ? undefined : reject(error)));
        request.on('done', (summary: { rowsAffected?: number[] }) => {
          const affected = columns.length === 0 ? (summary.rowsAffected ?? []).reduce((a, b) => a + b, 0) : null;
          finish({ columns, rows, affected, truncated, elapsedMS: Date.now() - started });
        });
        request.query(text);
      });
    } finally {
      signal.removeEventListener('abort', onAbort);
    }
  }

  private name(schema: string, table: string): string {
    const quote = (identifier: string) => `[${identifier.replace(/]/g, ']]')}]`;
    return `${quote(schema)}.${quote(table)}`;
  }

  page(schema: string, table: string, where: string, orderBy: string, offset: number, limit: number): string {
    const c = clauses(where, orderBy);
    return `SELECT * FROM ${this.name(schema, table)}${c.where}${c.orderBy || ' ORDER BY (SELECT NULL)'} OFFSET ${offset} ROWS FETCH NEXT ${limit} ROWS ONLY`;
  }

  count(schema: string, table: string, where: string): string {
    return `SELECT COUNT_BIG(*) FROM ${this.name(schema, table)}${clauses(where, '').where}`;
  }

  explain(text: string): string {
    return text;
  }

  /** The estimated plan as text, without running the statement: SHOWPLAN must be alone in its batch. */
  async explainRun(text: string, signal: AbortSignal): Promise<Result> {
    await this.db.request().batch('SET SHOWPLAN_TEXT ON');
    try {
      return await this.query(text, 2000, signal);
    } finally {
      await this.db.request().batch('SET SHOWPLAN_TEXT OFF').catch(() => undefined);
    }
  }

  async close(): Promise<void> {
    await this.pool?.close().catch(() => undefined);
  }
}
