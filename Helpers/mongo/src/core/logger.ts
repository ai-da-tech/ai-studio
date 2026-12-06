/** The helper's log goes to stderr, which AI Studio keeps for errors; stdout carries only replies. */
function write(level: string, message: string, meta?: unknown): void {
  process.stderr.write(`${new Date().toISOString()} ${level} ${message}${meta === undefined ? '' : ' ' + safe(meta)}\n`);
}

function safe(meta: unknown): string {
  try {
    return JSON.stringify(meta);
  } catch {
    return String(meta);
  }
}

export const logger = {
  info(message: string, meta?: unknown): void {
    write('INFO ', message, meta);
  },
  warn(message: string, meta?: unknown): void {
    write('WARN ', message, meta);
  },
  error(message: string, meta?: unknown): void {
    write('ERROR', message, meta);
  }
};
