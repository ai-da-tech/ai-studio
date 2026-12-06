/** Where to connect, as the project's MCP server for the database has it. */
export interface Connection {
  host: string;
  port?: number;
  database?: string;
  user?: string;
  password?: string;
  ssl?: boolean;
}

export interface Column {
  name: string;
  type: string;
}

/** A statement's outcome: rows as text (null is SQL's NULL), or how many rows it changed. */
export interface Result {
  columns: Column[];
  rows: (string | null)[][];
  /** Rows changed by INSERT, UPDATE, DELETE…; null for a query. */
  affected: number | null;
  /** More rows came than were asked for; the rest were not read. */
  truncated: boolean;
  elapsedMS: number;
}

export interface SchemaObjects {
  schema: string;
  objects: { name: string; kind: 'table' | 'view' }[];
}

export interface ColumnInfo {
  name: string;
  type: string;
  nullable: boolean;
  default: string | null;
  primaryKey: boolean;
}

export interface IndexInfo {
  name: string;
  columns: string;
  unique: boolean;
  primary: boolean;
}

/** What the Databases page asks of any SQL database. */
export interface Engine {
  connect(connection: Connection): Promise<{ version: string }>;
  tree(): Promise<SchemaObjects[]>;
  columns(schema: string, table: string): Promise<ColumnInfo[]>;
  indexes(schema: string, table: string): Promise<IndexInfo[]>;
  /** Runs `sql`, reading at most `maxRows` rows. */
  query(sql: string, maxRows: number, signal: AbortSignal): Promise<Result>;
  /** A table's rows a page at a time, with an optional WHERE and ORDER BY written by the user. */
  page(schema: string, table: string, where: string, orderBy: string, offset: number, limit: number): string;
  count(schema: string, table: string, where: string): string;
  explain(sql: string): string;
  /** For a database whose plan takes more than one statement; `explain` is used without it. */
  explainRun?(sql: string, signal: AbortSignal): Promise<Result>;
  close(): Promise<void>;
}

/** A value as the grid shows it. */
export function cell(value: unknown): string | null {
  if (value === null || value === undefined) return null;
  if (typeof value === 'string') return value;
  if (typeof value === 'number' || typeof value === 'bigint' || typeof value === 'boolean') return String(value);
  if (value instanceof Date) return Number.isNaN(value.getTime()) ? String(value) : value.toISOString();
  if (Buffer.isBuffer(value)) {
    const hex = value.subarray(0, 64).toString('hex');
    return `\\x${hex}${value.length > 64 ? '…' : ''}`;
  }
  try {
    return JSON.stringify(value, (_key, inner) => (typeof inner === 'bigint' ? String(inner) : inner));
  } catch {
    return String(value);
  }
}

export function clauses(where: string, orderBy: string): { where: string; orderBy: string } {
  const w = where.trim().replace(/^where\s+/i, '');
  const o = orderBy.trim().replace(/^order\s+by\s+/i, '');
  return { where: w ? ` WHERE ${w}` : '', orderBy: o ? ` ORDER BY ${o}` : '' };
}
