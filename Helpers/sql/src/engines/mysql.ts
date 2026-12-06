import { createConnection, type Connection as MySQLConnection, type FieldPacket } from 'mysql2';
import { cell, clauses, type ColumnInfo, type Connection, type Engine, type IndexInfo, type Result, type SchemaObjects } from './engine';
import { group } from './postgres';

/** MySQL and MariaDB, through mysql2. */
export class MySQL implements Engine {
  private db?: MySQLConnection;
  private connection?: Connection;
  /** A statement stopped early still ends, and its KILL still lands, after its answer: the next one waits for both. */
  private busy: Promise<unknown> = Promise.resolve();

  async connect(connection: Connection): Promise<{ version: string }> {
    this.connection = connection;
    this.db = createConnection(this.options(connection));
    const [rows] = await this.run<{ version: string }[]>('SELECT VERSION() AS version');
    return { version: `MySQL ${rows[0]?.version ?? ''}` };
  }

  private options(connection: Connection) {
    return {
      host: connection.host,
      port: connection.port ?? 3306,
      database: connection.database || undefined,
      user: connection.user,
      password: connection.password,
      ssl: connection.ssl ? { rejectUnauthorized: false } : undefined,
      // MySQL 8's default sign-in asks for the server's key when there is no TLS. Taken only on this Mac, where no
      // one stands between; a server elsewhere needs TLS, as the driver says.
      allowPublicKeyRetrieval: !connection.ssl && ['127.0.0.1', 'localhost', '::1'].includes(connection.host),
      multipleStatements: true,
      // Dates, decimals and big numbers as the server writes them.
      dateStrings: true,
      supportBigNumbers: true,
      bigNumberStrings: true,
      decimalNumbers: false
    };
  }

  private async run<T>(sql: string, values: unknown[] = []): Promise<[T, FieldPacket[]]> {
    const db = this.db;
    if (!db) throw new Error('Not connected.');
    await this.busy;
    return new Promise((resolve, reject) => {
      db.query(sql, values, (error, rows, fields) => (error ? reject(error) : resolve([rows as T, fields as FieldPacket[]])));
    });
  }

  async tree(): Promise<SchemaObjects[]> {
    const [rows] = await this.run<{ s: string; n: string; t: string }[]>(
      `SELECT table_schema AS s, table_name AS n, table_type AS t FROM information_schema.tables
       WHERE table_schema NOT IN ('mysql', 'information_schema', 'performance_schema', 'sys')
       ORDER BY table_schema = DATABASE() DESC, table_schema, table_name`
    );
    return group(rows.map((r) => ({ schema: r.s, name: r.n, kind: r.t === 'VIEW' ? 'view' : 'table' })));
  }

  async columns(schema: string, table: string): Promise<ColumnInfo[]> {
    const [rows] = await this.run<{ n: string; t: string; nl: string; d: string | null; k: string }[]>(
      `SELECT column_name AS n, column_type AS t, is_nullable AS nl, column_default AS d, column_key AS k
       FROM information_schema.columns WHERE table_schema = ? AND table_name = ? ORDER BY ordinal_position`,
      [schema, table]
    );
    return rows.map((r) => ({ name: r.n, type: r.t, nullable: r.nl === 'YES', default: r.d, primaryKey: r.k === 'PRI' }));
  }

  async indexes(schema: string, table: string): Promise<IndexInfo[]> {
    const [rows] = await this.run<{ n: string; c: string; u: number }[]>(
      `SELECT index_name AS n, GROUP_CONCAT(column_name ORDER BY seq_in_index) AS c, MIN(non_unique) = 0 AS u
       FROM information_schema.statistics WHERE table_schema = ? AND table_name = ? GROUP BY index_name ORDER BY index_name`,
      [schema, table]
    );
    return rows.map((r) => ({ name: r.n, columns: r.c, unique: Number(r.u) === 1, primary: r.n === 'PRIMARY' }));
  }

  async query(sql: string, maxRows: number, signal: AbortSignal): Promise<Result> {
    const db = this.db;
    if (!db) throw new Error('Not connected.');
    await this.busy;
    const started = Date.now();
    let killed: Promise<void> = Promise.resolve();
    let ended!: () => void;
    const end = new Promise<void>((resolve) => (ended = resolve));
    this.busy = end.then(() => killed);
    const onAbort = () => (killed = this.kill(db.threadId));
    signal.addEventListener('abort', onAbort);
    try {
      // Rows are read as they come and the rest left unread once there are enough.
      return await new Promise<Result>((resolve, reject) => {
        const rows: (string | null)[][] = [];
        let columns: { name: string; type: string }[] = [];
        let affected: number | null = null;
        let truncated = false;
        const query = db.query({ sql, rowsAsArray: true });
        query.on('fields', (fields: FieldPacket[] | undefined) => {
          // A statement without rows sends no fields.
          if (!fields) return;
          columns = fields.map((f) => ({ name: f.name, type: typeName(f.type) }));
          rows.length = 0;
          affected = null;
        });
        let done = false;
        const finish = (result: Result) => {
          if (!done) {
            done = true;
            resolve(result);
          }
        };
        query.on('result', (row: unknown) => {
          if (done) return;
          if (Array.isArray(row)) {
            if (rows.length < maxRows) {
              rows.push(row.map(cell));
            } else {
              // Enough: the statement is stopped on the server rather than read to its end.
              truncated = true;
              finish({ columns, rows, affected: null, truncated, elapsedMS: Date.now() - started });
              killed = this.kill(db.threadId);
            }
          } else if (row && typeof row === 'object' && 'affectedRows' in row) {
            affected = Number((row as { affectedRows: number }).affectedRows);
            if (columns.length === 0) rows.length = 0;
          }
        });
        query.on('error', (error) => {
          ended();
          if (!done) reject(error);
        });
        query.on('end', () => ended());
        query.on('end', () => finish({ columns: affected !== null && rows.length === 0 ? [] : columns, rows, affected: rows.length ? null : affected, truncated, elapsedMS: Date.now() - started }));
      });
    } finally {
      signal.removeEventListener('abort', onAbort);
    }
  }

  private async kill(thread: number | null): Promise<void> {
    if (!thread || !this.connection) return;
    const other = createConnection(this.options(this.connection));
    await new Promise<void>((resolve) => other.query(`KILL QUERY ${Number(thread)}`, () => resolve()));
    other.end();
  }

  private name(schema: string, table: string): string {
    const quote = (identifier: string) => '`' + identifier.replace(/`/g, '``') + '`';
    return `${quote(schema)}.${quote(table)}`;
  }

  page(schema: string, table: string, where: string, orderBy: string, offset: number, limit: number): string {
    const c = clauses(where, orderBy);
    return `SELECT * FROM ${this.name(schema, table)}${c.where}${c.orderBy} LIMIT ${limit} OFFSET ${offset}`;
  }

  count(schema: string, table: string, where: string): string {
    return `SELECT COUNT(*) FROM ${this.name(schema, table)}${clauses(where, '').where}`;
  }

  explain(sql: string): string {
    return `EXPLAIN ${sql}`;
  }

  async close(): Promise<void> {
    this.db?.end();
  }
}

/** mysql2's type codes, as the column header names them. */
function typeName(code: number | undefined): string {
  const names: Record<number, string> = {
    0: 'decimal', 1: 'tinyint', 2: 'smallint', 3: 'int', 4: 'float', 5: 'double', 6: 'null', 7: 'timestamp', 8: 'bigint',
    9: 'mediumint', 10: 'date', 11: 'time', 12: 'datetime', 13: 'year', 15: 'varchar', 16: 'bit', 245: 'json', 246: 'decimal',
    247: 'enum', 248: 'set', 249: 'tinyblob', 250: 'mediumblob', 251: 'longblob', 252: 'blob', 253: 'varchar', 254: 'char', 255: 'geometry'
  };
  return code === undefined ? '' : (names[code] ?? String(code));
}
