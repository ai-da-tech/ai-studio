import { createClient, type RedisClientType } from 'redis';
import type { Connection } from './engines/engine';

export interface KeyInfo {
  key: string;
  type: string;
  /** Milliseconds left; -1 without expiry. */
  ttl: number;
}

/** A key's value as the page shows it, in pieces of at most `limit` for the big kinds. */
export interface KeyValue {
  key: string;
  type: string;
  ttl: number;
  /** Elements in a list, set, sorted set, hash or stream; a string's length. */
  size: number;
  /** A string's text. */
  text?: string;
  /** Hash fields, sorted-set members with scores, stream entries: two columns. */
  pairs?: [string, string][];
  /** List and set elements. */
  items?: string[];
  truncated: boolean;
}

export class Redis {
  private client?: RedisClientType;

  async connect(connection: Connection): Promise<{ version: string }> {
    this.client = createClient({
      socket: { host: connection.host, port: connection.port ?? 6379, tls: connection.ssl ? true : undefined, reconnectStrategy: false },
      username: connection.user || undefined,
      password: connection.password || undefined,
      database: connection.database ? Number(connection.database) : undefined,
      name: 'ai-studio'
    } as never) as RedisClientType;
    this.client.on('error', () => undefined);
    await this.client.connect();
    const info = await this.client.info('server');
    const version = /redis_version:([^\r\n]+)/.exec(info)?.[1] ?? '';
    return { version: `Redis ${version}` };
  }

  private get db(): RedisClientType {
    if (!this.client) throw new Error('Not connected.');
    return this.client;
  }

  async info(): Promise<{ keys: number; memory: string }> {
    const keys = await this.db.dbSize();
    const memory = /used_memory_human:([^\r\n]+)/.exec(await this.db.info('memory'))?.[1] ?? '';
    return { keys, memory };
  }

  /** One step of SCAN, with each key's type and time to live. */
  async scan(pattern: string, cursor: string, count: number): Promise<{ cursor: string; keys: KeyInfo[] }> {
    const reply = (await this.db.sendCommand(['SCAN', cursor, 'MATCH', pattern || '*', 'COUNT', String(count)])) as [string, string[]];
    const keys = reply[1];
    const multi = this.db.multi();
    for (const key of keys) {
      multi.type(key);
      multi.pTTL(key);
    }
    const answers = keys.length ? ((await multi.exec()) as unknown[]) : [];
    return {
      cursor: reply[0],
      keys: keys.map((key, index) => ({ key, type: String(answers[index * 2]), ttl: Number(answers[index * 2 + 1]) }))
    };
  }

  async value(key: string, limit: number): Promise<KeyValue> {
    const type = await this.db.type(key);
    const ttl = await this.db.pTTL(key);
    const base = { key, type, ttl, truncated: false };
    switch (type) {
      case 'string': {
        const text = (await this.db.get(key)) ?? '';
        return { ...base, size: text.length, text: text.length > 1_000_000 ? text.slice(0, 1_000_000) : text, truncated: text.length > 1_000_000 };
      }
      case 'hash': {
        const size = await this.db.hLen(key);
        const scanned = (await this.db.sendCommand(['HSCAN', key, '0', 'COUNT', String(limit)])) as [string, string[]];
        return { ...base, size, pairs: pairs(scanned[1]).slice(0, limit), truncated: size > limit };
      }
      case 'list': {
        const size = await this.db.lLen(key);
        return { ...base, size, items: await this.db.lRange(key, 0, limit - 1), truncated: size > limit };
      }
      case 'set': {
        const size = await this.db.sCard(key);
        const scanned = (await this.db.sendCommand(['SSCAN', key, '0', 'COUNT', String(limit)])) as [string, string[]];
        return { ...base, size, items: scanned[1].slice(0, limit), truncated: size > limit };
      }
      case 'zset': {
        const size = await this.db.zCard(key);
        const reply = (await this.db.sendCommand(['ZRANGE', key, '0', String(limit - 1), 'WITHSCORES'])) as unknown[];
        // RESP3 pairs each member with its score; RESP2 gives them one after the other.
        const scored = Array.isArray(reply[0])
          ? (reply as [unknown, unknown][]).map(([member, score]) => [String(member), String(score)] as [string, string])
          : pairs(reply.map(String));
        return { ...base, size, pairs: scored, truncated: size > limit };
      }
      case 'stream': {
        const size = await this.db.xLen(key);
        const entries = (await this.db.sendCommand(['XREVRANGE', key, '+', '-', 'COUNT', String(limit)])) as [string, string[]][];
        return {
          ...base,
          size,
          pairs: entries.map(([id, fields]) => [id, JSON.stringify(Object.fromEntries(pairs(fields)))]),
          truncated: size > limit
        };
      }
      default: {
        // JSON and the other modules' types: what DUMP-free commands can say.
        try {
          const text = (await this.db.sendCommand(['JSON.GET', key])) as string;
          return { ...base, size: text.length, text };
        } catch {
          return { ...base, size: 0, text: '' };
        }
      }
    }
  }

  /** A command typed in the console, split as redis-cli splits it; its reply as text. */
  async command(line: string): Promise<string> {
    const args = split(line);
    if (args.length === 0) return '';
    return format(await this.db.sendCommand(args), '');
  }

  async close(): Promise<void> {
    await this.client?.quit().catch(() => undefined);
  }
}

function pairs(flat: string[]): [string, string][] {
  const list: [string, string][] = [];
  for (let index = 0; index + 1 < flat.length; index += 2) list.push([flat[index], flat[index + 1]]);
  return list;
}

/** Words, and quoted strings with their escapes, as redis-cli reads a line. */
export function split(line: string): string[] {
  const args: string[] = [];
  const pattern = /"((?:\\.|[^"\\])*)"|'((?:\\.|[^'\\])*)'|(\S+)/g;
  for (const match of line.matchAll(pattern)) {
    if (match[1] !== undefined) args.push(match[1].replace(/\\(.)/g, (_all, c: string) => ({ n: '\n', t: '\t', r: '\r' })[c] ?? c));
    else if (match[2] !== undefined) args.push(match[2].replace(/\\'/g, "'"));
    else args.push(match[3]);
  }
  return args;
}

/** A reply as redis-cli prints it. */
function format(reply: unknown, indent: string): string {
  if (reply === null || reply === undefined) return '(nil)';
  if (typeof reply === 'number') return `(integer) ${reply}`;
  if (typeof reply === 'string') return JSON.stringify(reply);
  if (Buffer.isBuffer(reply)) return JSON.stringify(reply.toString());
  if (Array.isArray(reply)) {
    if (reply.length === 0) return '(empty array)';
    return reply.map((item, index) => `${index === 0 ? '' : indent}${index + 1}) ${format(item, indent + '   ')}`).join('\n');
  }
  if (typeof reply === 'object') {
    const entries = reply instanceof Map ? [...reply.entries()] : Object.entries(reply as object);
    return entries.map(([key, value], index) => `${index === 0 ? '' : indent}${index + 1}) ${JSON.stringify(String(key))} → ${format(value, indent + '   ')}`).join('\n');
  }
  return String(reply);
}
