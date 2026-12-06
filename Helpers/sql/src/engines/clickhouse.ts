import { createClient, type ClickHouseClient } from '@clickhouse/client';
import { cell, clauses, type ColumnInfo, type Connection, type Engine, type IndexInfo, type Result, type SchemaObjects } from './engine';
import { group } from './postgres';

/** ClickHouse over HTTP, through ClickHouse's own client. */
export class ClickHouse implements Engine {
  private client?: ClickHouseClient;

  async connect(connection: Connection): Promise<{ version: string }> {
    const scheme = connection.ssl === false ? 'http' : 'https';
    const port = connection.port ?? (scheme === 'https' ? 8443 : 8123);
    this.client = createClient({
      url: `${scheme}://${connection.host}:${port}`,
      username: connection.user || 'default',
      password: connection.password ?? '',
      database: connection.database || undefined,
      application: 'AI Studio',
      request_timeout: 300_000
    });
    const result = await this.client.query({ query: 'SELECT version() AS v', format: 'JSONEachRow' });
    const rows = (await result.json()) as { v: string }[];
    return { version: `ClickHouse ${rows[0]?.v ?? ''}` };
  }

  private get db(): ClickHouseClient {
    if (!this.client) throw new Error('Not connected.');
    return this.client;
  }

  private async rows<T>(query: string, params: Record<string, unknown> = {}): Promise<T[]> {
    const result = await this.db.query({ query, format: 'JSONEachRow', query_params: params });
    return (await result.json()) as T[];
  }

  async tree(): Promise<SchemaObjects[]> {
    const rows = await this.rows<{ s: string; n: string; e: string }>(
      `SELECT database AS s, name AS n, engine AS e FROM system.tables
       WHERE database NOT IN ('system', 'INFORMATION_SCHEMA', 'information_schema')
       ORDER BY database = currentDatabase() DESC, database, name`
    );
    return group(rows.map((r) => ({ schema: r.s, name: r.n, kind: r.e.includes('View') ? 'view' : 'table' })));
  }

  async columns(schema: string, table: string): Promise<ColumnInfo[]> {
    const rows = await this.rows<{ name: string; type: string; default_expression: string; is_in_primary_key: number }>(
      `SELECT name, type, default_expression, is_in_primary_key FROM system.columns
       WHERE database = {s:String} AND table = {t:String} ORDER BY position`,
      { s: schema, t: table }
    );
    return rows.map((r) => ({
      name: r.name,
      type: r.type,
      nullable: r.type.startsWith('Nullable('),
      default: r.default_expression || null,
      primaryKey: Number(r.is_in_primary_key) === 1
    }));
  }

  async indexes(schema: string, table: string): Promise<IndexInfo[]> {
    const keys = await this.rows<{ sorting_key: string; primary_key: string }>(
      'SELECT sorting_key, primary_key FROM system.tables WHERE database = {s:String} AND name = {t:String}',
      { s: schema, t: table }
    );
    const skipping = await this.rows<{ name: string; type: string; expr: string }>(
      'SELECT name, type, expr FROM system.data_skipping_indices WHERE database = {s:String} AND table = {t:String}',
      { s: schema, t: table }
    );
    const list: IndexInfo[] = [];
    if (keys[0]?.primary_key) list.push({ name: 'PRIMARY KEY', columns: keys[0].primary_key, unique: false, primary: true });
    if (keys[0]?.sorting_key && keys[0].sorting_key !== keys[0].primary_key) list.push({ name: 'ORDER BY', columns: keys[0].sorting_key, unique: false, primary: false });
    for (const index of skipping) list.push({ name: index.name, columns: `${index.expr} (${index.type})`, unique: false, primary: false });
    return list;
  }

  async query(sql: string, maxRows: number, signal: AbortSignal): Promise<Result> {
    const started = Date.now();
    const trimmed = sql.trim().replace(/;\s*$/, '');
    // Statements that answer with rows go through a format; the others are commands.
    if (/^(select|with|show|describe|desc|explain|exists)\b/i.test(trimmed)) {
      const result = await this.db.query({
        query: trimmed,
        format: 'JSONCompactEachRowWithNamesAndTypes',
        abort_signal: signal,
        clickhouse_settings: { max_result_rows: String(maxRows + 1), result_overflow_mode: 'break' }
      });
      const lines = (await result.json()) as unknown[][];
      const [names = [], types = [], ...rows] = lines;
      return {
        columns: names.map((name, index) => ({ name: String(name), type: String(types[index] ?? '') })),
        rows: rows.slice(0, maxRows).map((row) => row.map(cell)),
        affected: null,
        truncated: rows.length > maxRows,
        elapsedMS: Date.now() - started
      };
    }
    const answer = await this.db.command({ query: trimmed, abort_signal: signal });
    const written = Number((answer.summary as { written_rows?: string } | undefined)?.written_rows ?? 0);
    return { columns: [], rows: [], affected: written, truncated: false, elapsedMS: Date.now() - started };
  }

  private name(schema: string, table: string): string {
    const quote = (identifier: string) => '`' + identifier.replace(/`/g, '\\`') + '`';
    return `${quote(schema)}.${quote(table)}`;
  }

  page(schema: string, table: string, where: string, orderBy: string, offset: number, limit: number): string {
    const c = clauses(where, orderBy);
    return `SELECT * FROM ${this.name(schema, table)}${c.where}${c.orderBy} LIMIT ${limit} OFFSET ${offset}`;
  }

  count(schema: string, table: string, where: string): string {
    return `SELECT count() FROM ${this.name(schema, table)}${clauses(where, '').where}`;
  }

  explain(sql: string): string {
    return `EXPLAIN ${sql}`;
  }

  async close(): Promise<void> {
    await this.client?.close().catch(() => undefined);
  }
}
