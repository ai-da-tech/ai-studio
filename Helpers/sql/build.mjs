// Bundles the helper and its drivers into one file in the app, App/DatabaseHelper/sql-helper.js, and lists the
// packages bundled with their licenses beside it.
import * as esbuild from 'esbuild';
import { readFileSync, writeFileSync } from 'node:fs';

const result = await esbuild.build({
  entryPoints: ['src/main.ts'],
  bundle: true,
  outfile: '../../App/DatabaseHelper/sql-helper.js',
  format: 'cjs',
  platform: 'node',
  target: 'node18',
  minify: true,
  legalComments: 'none',
  metafile: true,
  // pg's optional native binding and Kerberos load only when installed.
  external: ['pg-native', 'kerberos'],
  logLevel: 'info'
});

const packages = new Map();
for (const input of Object.keys(result.metafile.inputs)) {
  const at = input.lastIndexOf('node_modules/');
  if (at < 0) continue;
  const name = /^((?:@[^/]+\/)?[^/]+)/.exec(input.slice(at + 'node_modules/'.length))[1];
  const root = input.slice(0, at) + 'node_modules/' + name;
  if (packages.has(root)) continue;
  const manifest = JSON.parse(readFileSync(`${root}/package.json`, 'utf8'));
  packages.set(root, `- ${manifest.name} ${manifest.version}, ${manifest.license ?? 'see its package'}`);
}
const lines = [...new Set(packages.values())].sort((a, b) => a.localeCompare(b));
writeFileSync(
  '../../App/DatabaseHelper/SQLHelper-LICENSES.txt',
  "AI Studio's database helper (sql-helper.js) bundles the following, each under its license:\n\n" + lines.join('\n') + '\n'
);
