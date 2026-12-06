// AI Studio's MongoDB helper: the core of the mongo-compass extension behind a line protocol on stdin and
// stdout. A request is `{"id": 1, "method": "find", "params": {…}}` on one line; the reply is
// `{"id": 1, "result": …}` or `{"id": 1, "error": {"message": "…"}}`. `{"method": "cancel", "params": {"id": 1}}`
// stops request 1. One helper serves one connection; AI Studio starts one per database it shows.
import { createInterface } from 'node:readline';
import { EJSON, type Document } from 'bson';
import { MongoClient } from 'mongodb';
import { DataService, Namespace } from './core/dataService';
import { parseShellBSON, parsePipeline, parseSort } from './core/bsonParser';
import { toShellSyntax } from './core/shellFormat';
import { getConfig } from './core/config';
import type { QueryState } from './core/types';

let client: MongoClient | undefined;
let service: DataService | undefined;
const running = new Map<number, AbortController>();

type Params = Record<string, unknown>;

function text(params: Params, name: string): string {
  const value = params[name];
  return typeof value === 'string' ? value : '';
}

function number(params: Params, name: string, fallback: number): number {
  const value = params[name];
  return typeof value === 'number' && Number.isFinite(value) ? value : fallback;
}

function namespace(params: Params): Namespace {
  return new Namespace(text(params, 'database'), text(params, 'collection'));
}

function connected(): DataService {
  if (!service) throw new Error('Not connected.');
  return service;
}

/** A document for AI Studio: canonical Extended JSON, which keeps every type, and mongosh's way of writing it. */
function shown(document: Document): { ejson: string; shell: string } {
  return { ejson: EJSON.stringify(document, { relaxed: false }), shell: toShellSyntax(document) };
}

/** Anything else with BSON values in it, as relaxed Extended JSON. */
function plain(value: unknown): unknown {
  return EJSON.serialize({ value } as Document, { relaxed: true }).value;
}

function query(params: Params): QueryState {
  const config = getConfig();
  const collationText = text(params, 'collation');
  return {
    filter: parseShellBSON(text(params, 'filter')),
    filterText: text(params, 'filter'),
    project: parseShellBSON(text(params, 'project')),
    projectText: text(params, 'project'),
    sort: parseSort(text(params, 'sort')),
    sortText: text(params, 'sort'),
    collation: collationText.trim() ? parseShellBSON(collationText) : null,
    collationText,
    skip: number(params, 'skip', 0),
    limit: number(params, 'limit', config.defaultLimit),
    maxTimeMS: number(params, 'maxTimeMS', config.maxTimeMS)
  };
}

/** The filter that picks one document: its `_id`, sent back as AI Studio got it. */
function byID(params: Params): Document {
  return { _id: EJSON.parse(text(params, 'id'), { relaxed: false }) };
}

const methods: Record<string, (params: Params, signal: AbortSignal) => Promise<unknown>> = {
  async connect(params) {
    await client?.close().catch(() => undefined);
    const uri = text(params, 'uri');
    const lower = uri.toLowerCase();
    client = new MongoClient(uri, {
      appName: 'AI Studio',
      ...(lower.includes('serverselectiontimeoutms') ? {} : { serverSelectionTimeoutMS: getConfig().connectionTimeoutMS })
    });
    await client.connect();
    service = new DataService(client, 'ai-studio');
    const hello = await client.db('admin').command({ hello: 1 });
    const build = await client.db('admin').command({ buildInfo: 1 }).catch(() => ({}) as Document);
    const topology = hello.msg === 'isdbgrid' ? 'sharded' : hello.setName ? 'replicaSet' : 'standalone';
    return { topology, version: build.version ?? null, setName: hello.setName ?? null };
  },

  async listDatabases() {
    return (await connected().listDatabases()).map((db) => ({ name: db.name, sizeOnDisk: db.sizeOnDisk ?? null, empty: db.empty ?? false }));
  },

  async listCollections(params) {
    return (await connected().listCollections(text(params, 'database'))).map((c) => ({ name: c.name, type: c.type }));
  },

  async find(params, signal) {
    const state = query(params);
    const result = await connected().find(namespace(params), state, { maxTimeMS: state.maxTimeMS, signal });
    return { documents: result.documents.map(shown), count: result.count, totalCount: result.totalCount, elapsedMS: result.elapsedMS };
  },

  async aggregate(params, signal) {
    const started = Date.now();
    const pipeline = parsePipeline(text(params, 'pipeline'));
    const writes = pipeline.some((stage) => '$out' in stage || '$merge' in stage);
    const limit = number(params, 'limit', 0);
    const documents = await connected().aggregate(
      namespace(params),
      limit > 0 && !writes ? [...pipeline, { $limit: limit }] : pipeline,
      { promoteValues: false } as Document,
      { maxTimeMS: number(params, 'maxTimeMS', getConfig().maxTimeMS), signal }
    );
    return { documents: documents.map(shown), elapsedMS: Date.now() - started };
  },

  async insert(params) {
    const parsed = parseShellBSON(text(params, 'documents')) as Document | Document[];
    const ns = namespace(params);
    if (Array.isArray(parsed)) return { inserted: await connected().insertMany(ns, parsed) };
    await connected().insertOne(ns, parsed);
    return { inserted: 1 };
  },

  async replace(params) {
    return connected().replaceOne(namespace(params), byID(params), parseShellBSON(text(params, 'document')));
  },

  async delete(params) {
    return { deleted: await connected().deleteOne(namespace(params), byID(params)) };
  },

  async indexes(params) {
    const ns = namespace(params);
    const [indexes, usage] = await Promise.all([connected().listIndexes(ns), connected().listIndexStats(ns)]);
    return indexes.map((index) => {
      const stat = usage.stats.find((s) => s.name === index.name) as Document | undefined;
      return {
        name: index.name,
        key: toShellSyntax(index.key),
        unique: index.unique ?? false,
        sparse: index.sparse ?? false,
        hidden: index.hidden ?? false,
        expireAfterSeconds: index.expireAfterSeconds ?? null,
        partial: index.partialFilterExpression ? toShellSyntax(index.partialFilterExpression) : null,
        ops: stat?.accesses?.ops ?? null,
        since: stat?.accesses?.since ? String(stat.accesses.since) : null
      };
    });
  },

  async createIndex(params) {
    const options = text(params, 'options').trim() ? parseShellBSON(text(params, 'options')) : {};
    return { name: await connected().createIndex(namespace(params), parseShellBSON(text(params, 'keys')), options) };
  },

  async dropIndex(params) {
    await connected().dropIndex(namespace(params), text(params, 'name'));
    return {};
  },

  async schema(params, signal) {
    const filter = text(params, 'filter').trim() ? parseShellBSON(text(params, 'filter')) : {};
    const analysis = await connected().analyzeSchema(namespace(params), filter, number(params, 'sampleSize', getConfig().schemaSampleSize), { signal });
    return plain(analysis);
  },

  async explain(params) {
    const summary = await connected().explainFind(namespace(params), query(params));
    return plain({ ...summary, raw: undefined, rawText: toShellSyntax(summary.raw) });
  },

  async dropDatabase(params) {
    return { dropped: await connected().dropDatabase(text(params, 'database')) };
  },

  async stats(params) {
    return plain(await connected().collectionSizes(text(params, 'database'), text(params, 'collection')));
  }
};

function reply(message: Document): void {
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
  const handler = method ? methods[method] : undefined;
  if (id === undefined) return;
  if (!handler) {
    reply({ id, error: { message: `Unknown method ${String(method)}` } });
    return;
  }
  const controller = new AbortController();
  running.set(id, controller);
  handler(params, controller.signal)
    .then((result) => reply({ id, result: result ?? null }))
    .catch((error: Error) => {
      const message = controller.signal.aborted
        ? 'Cancelled.'
        : error.name === 'MongoOperationTimeoutError'
          ? `The query took longer than Max Time MS (${number(params, 'maxTimeMS', getConfig().maxTimeMS)} ms).`
          : error.message;
      reply({ id, error: { message, name: error.name } });
    })
    .finally(() => running.delete(id));
});
lines.on('close', () => {
  void client?.close().finally(() => process.exit(0));
  if (!client) process.exit(0);
});
