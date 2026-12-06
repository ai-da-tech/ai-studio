// AI Studio's database helper: PostgreSQL, MySQL, SQL Server, ClickHouse and Redis through their own drivers,
// behind the same line protocol as the MongoDB helper — `{"id", "method", "params"}` in, `{"id", "result" |
// "error"}` out, `{"method": "cancel", "params": {"id"}}` stops a request. One helper serves one connection.
import { createInterface } from 'node:readline';
import type { Connection, Engine } from './engines/engine';
import { Postgres } from './engines/postgres';
import { MySQL } from './engines/mysql';
import { SQLServer } from './engines/mssql';
import { ClickHouse } from './engines/clickhouse';
import { Redis } from './redis';

type Params = Record<string, unknown>;

let engine: Engine | undefined;
let redis: Redis | undefined;
const running = new Map<number, AbortController>();

function text(params: Params, name: string): string {
  const value = params[name];
  return typeof value === 'string' ? value : '';
}

function number(params: Params, name: string, fallback: number): number {
  const value = params[name];
  return typeof value === 'number' && Number.isFinite(value) ? value : fallback;
}

function sql(): Engine {
  if (!engine) throw new Error('Not connected.');
  return engine;
}

function keys(): Redis {
  if (!redis) throw new Error('Not connected.');
  return redis;
}

const methods: Record<string, (params: Params, signal: AbortSignal) => Promise<unknown>> = {
  async connect(params) {
    const connection: Connection = {
      host: text(params, 'host') || 'localhost',
      port: typeof params.port === 'number' ? params.port : undefined,
      database: text(params, 'database'),
      user: text(params, 'user'),
      password: text(params, 'password'),
      ssl: typeof params.ssl === 'boolean' ? params.ssl : undefined
    };
    const kind = text(params, 'engine');
    if (kind === 'redis') {
      redis = new Redis();
      return redis.connect(connection);
    }
    engine = kind === 'postgres' ? new Postgres() : kind === 'mysql' ? new MySQL() : kind === 'mssql' ? new SQLServer() : kind === 'clickhouse' ? new ClickHouse() : undefined;
    if (!engine) throw new Error(`Unknown database ${kind}`);
    return engine.connect(connection);
  },

  // SQL
  tree: () => sql().tree(),
  columns: (params) => sql().columns(text(params, 'schema'), text(params, 'table')),
  indexes: (params) => sql().indexes(text(params, 'schema'), text(params, 'table')),
  query: (params, signal) => sql().query(text(params, 'sql'), number(params, 'maxRows', 1000), signal),
  async rows(params, signal) {
    const [schema, table, where, orderBy] = ['schema', 'table', 'where', 'orderBy'].map((name) => text(params, name));
    const offset = number(params, 'offset', 0);
    const limit = number(params, 'limit', 100);
    const page = await sql().query(sql().page(schema, table, where, orderBy, offset, limit), limit, signal);
    const counted = await sql().query(sql().count(schema, table, where), 1, signal).catch(() => undefined);
    const total = counted?.rows[0]?.[0];
    return { ...page, total: total === undefined || total === null ? null : Number(total) };
  },
  async explain(params, signal) {
    const engine = sql();
    const statement = text(params, 'sql');
    return engine.explainRun ? engine.explainRun(statement, signal) : engine.query(engine.explain(statement), 2000, signal);
  },

  // Redis
  redisInfo: () => keys().info(),
  scan: (params) => keys().scan(text(params, 'pattern'), text(params, 'cursor') || '0', number(params, 'count', 200)),
  value: (params) => keys().value(text(params, 'key'), number(params, 'limit', 200)),
  command: (params) => keys().command(text(params, 'line'))
};

function reply(message: Record<string, unknown>): void {
  process.stdout.write(JSON.stringify(message) + '\n');
}

const lines = createInterface({ input: process.stdin });
lines.on('line', (line) => {
  let request: { id?: number; method?: string; params?: Params };
  try {
    request = JSON.parse(line);
  } catch {
    return;
  }
  const { id, method, params = {} } = request;
  if (method === 'cancel') {
    running.get(number(params, 'id', -1))?.abort();
    return;
  }
  if (id === undefined) return;
  const handler = method ? methods[method] : undefined;
  if (!handler) {
    reply({ id, error: { message: `Unknown method ${String(method)}` } });
    return;
  }
  const controller = new AbortController();
  running.set(id, controller);
  handler(params, controller.signal)
    // A statement stopped on the server may still end without an error (MySQL's SLEEP answers 1): cancelled is cancelled.
    .then((result) => reply(controller.signal.aborted ? { id, error: { message: 'Cancelled.' } } : { id, result: result ?? null }))
    .catch((error: Error) => reply({ id, error: { message: controller.signal.aborted ? 'Cancelled.' : error.message || String(error) } }))
    .finally(() => running.delete(id));
});
lines.on('close', () => {
  Promise.allSettled([engine?.close(), redis?.close()]).finally(() => process.exit(0));
});
