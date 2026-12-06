import { Client, types } from 'pg';
import Cursor from 'pg-cursor';
import { cell, clauses, type Column, type ColumnInfo, type Connection, type Engine, type IndexInfo, type Result, type SchemaObjects } from './engine';

// Dates, numbers and JSON come as the server writes them, so nothing is lost on the way to the grid.
for (const oid of [1082, 1083, 1114, 1184, 1266, 20, 1700, 114, 3802]) {
  types.setTypeParser(oid, (value: string) => value);
}

export class Postgres implements Engine {
  private client?: Client;
  private connection?: Connection;
  private typeNames = new Map<number, string>();

  async connect(connection: Connection): Promise<{ version: string }> {
    this.connection = connection;
    this.client = new Client(this.options(connection));
    await this.client.connect();
    const version = await this.client.query('SHOW server_version');
    const names = await this.client.query('SELECT oid, typname FROM pg_type');
    for (const row of names.rows) this.typeNames.set(Number(row.oid), String(row.typname));
    return { version: `PostgreSQL ${version.rows[0].server_version}` };
  }

  private options(connection: Connection) {
    return {
      host: connection.host,
      port: connection.port ?? 5432,
      database: connection.database || undefined,
      user: connection.user,
      password: connection.password,
      ssl: connection.ssl ? { rejectUnauthorized: false } : undefined,
      application_name: 'AI Studio'
    };
  }

  private get db(): Client {
    if (!this.client) throw new Error('Not connected.');
    return this.client;
  }

  async tree(): Promise<SchemaObjects[]> {
    const { rows } = await this.db.query(`
      SELECT table_schema AS schema, table_name AS name, table_type AS type
      FROM information_schema.tables
      WHERE table_schema NOT IN ('pg_catalog', 'information_schema') AND table_schema NOT LIKE 'pg_toast%'
      ORDER BY table_schema = 'public' DESC, table_schema, table_name`);
    return group(rows.map((r) => ({ schema: r.schema, name: r.name, kind: r.type === 'VIEW' ? 'view' : 'table' })));
  }

  async columns(schema: string, table: string): Promise<ColumnInfo[]> {
    const { rows } = await this.db.query(
      `SELECT c.column_name, c.data_type, c.udt_name, c.is_nullable, c.column_default,
              EXISTS (SELECT 1 FROM information_schema.table_constraints t
                      JOIN information_schema.key_column_usage k USING (constraint_schema, constraint_name)
                      WHERE t.constraint_type = 'PRIMARY KEY' AND k.table_schema = c.table_schema
                        AND k.table_name = c.table_name AND k.column_name = c.column_name) AS pk
       FROM information_schema.columns c WHERE c.table_schema = $1 AND c.table_name = $2 ORDER BY c.ordinal_position`,
      [schema, table]
    );
    return rows.map((r) => ({
      name: r.column_name,
      type: r.data_type === 'USER-DEFINED' || r.data_type === 'ARRAY' ? r.udt_name : r.data_type,
      nullable: r.is_nullable === 'YES',
      default: r.column_default,
      primaryKey: r.pk
    }));
  }

  async indexes(schema: string, table: string): Promise<IndexInfo[]> {
    const { rows } = await this.db.query(
      `SELECT i.relname AS name, ix.indisunique AS unique, ix.indisprimary AS primary, pg_get_indexdef(ix.indexrelid) AS def
       FROM pg_index ix JOIN pg_class t ON t.oid = ix.indrelid JOIN pg_class i ON i.oid = ix.indexrelid
       JOIN pg_namespace n ON n.oid = t.relnamespace WHERE n.nspname = $1 AND t.relname = $2 ORDER BY i.relname`,
      [schema, table]
    );
    return rows.map((r) => ({ name: r.name, columns: String(r.def).replace(/^.*? USING /, ''), unique: r.unique, primary: r.primary }));
  }

  async query(sql: string, maxRows: number, signal: AbortSignal): Promise<Result> {
    const started = Date.now();
    const db = this.db;
    const onAbort = () => void this.cancel(db);
    signal.addEventListener('abort', onAbort);
    try {
      // Several statements can't go through a cursor: they run as one simple query, and the last one's rows show.
      if (/;\s*\S/.test(sql.trim().replace(/;\s*$/, '') + '')) {
        return await this.simple(db, sql, maxRows, started);
      }
      const cursor = db.query(new Cursor(sql, [], { rowMode: 'array' }));
      const rows = await cursor.read(maxRows + 1);
      const fields = (cursor as unknown as { _result?: { fields?: { name: string; dataTypeID: number }[]; rowCount?: number | null; command?: string } })._result;
      await cursor.close();
      const columns: Column[] = (fields?.fields ?? []).map((f) => ({ name: f.name, type: this.typeNames.get(f.dataTypeID) ?? String(f.dataTypeID) }));
      const writes = columns.length === 0 && fields?.command && fields.command !== 'SELECT';
      return {
        columns,
        rows: rows.slice(0, maxRows).map((row: unknown[]) => row.map(cell)),
        affected: writes ? (fields?.rowCount ?? 0) : null,
        truncated: rows.length > maxRows,
        elapsedMS: Date.now() - started
      };
    } finally {
      signal.removeEventListener('abort', onAbort);
    }
  }

  private async simple(db: Client, sql: string, maxRows: number, started: number): Promise<Result> {
    const answer = (await db.query({ text: sql, rowMode: 'array' } as never)) as unknown;
    const results = (Array.isArray(answer) ? answer : [answer]) as { fields: { name: string; dataTypeID: number }[]; rows: unknown[][]; rowCount: number | null; command: string }[];
    const last = results[results.length - 1];
    const columns = (last.fields ?? []).map((f) => ({ name: f.name, type: this.typeNames.get(f.dataTypeID) ?? String(f.dataTypeID) }));
    return {
      columns,
      rows: (last.rows ?? []).slice(0, maxRows).map((row) => row.map(cell)),
      affected: columns.length === 0 ? (last.rowCount ?? 0) : null,
      truncated: (last.rows ?? []).length > maxRows,
      elapsedMS: Date.now() - started
    };
  }

  /** Cancels the running statement from a second connection, as psql's ^C does. */
  private async cancel(db: Client): Promise<void> {
    const pid = (db as unknown as { processID?: number }).processID;
    if (!pid || !this.connection) return;
    const other = new Client(this.options(this.connection));
    try {
      await other.connect();
      await other.query('SELECT pg_cancel_backend($1)', [pid]);
    } finally {
      await other.end().catch(() => undefined);
    }
  }

  private name(schema: string, table: string): string {
    const quote = (identifier: string) => `"${identifier.replace(/"/g, '""')}"`;
    return `${quote(schema)}.${quote(table)}`;
  }

  page(schema: string, table: string, where: string, orderBy: string, offset: number, limit: number): string {
    const c = clauses(where, orderBy);
    return `SELECT * FROM ${this.name(schema, table)}${c.where}${c.orderBy} LIMIT ${limit} OFFSET ${offset}`;
  }

  count(schema: string, table: string, where: string): string {
    return `SELECT count(*) FROM ${this.name(schema, table)}${clauses(where, '').where}`;
  }

  explain(sql: string): string {
    return `EXPLAIN ${sql}`;
  }

  async close(): Promise<void> {
    await this.client?.end().catch(() => undefined);
  }
}

export function group(rows: { schema: string; name: string; kind: 'table' | 'view' }[]): SchemaObjects[] {
  const schemas = new Map<string, SchemaObjects>();
  for (const row of rows) {
    if (!schemas.has(row.schema)) schemas.set(row.schema, { schema: row.schema, objects: [] });
    schemas.get(row.schema)!.objects.push({ name: row.name, kind: row.kind });
  }
  return [...schemas.values()];
}
