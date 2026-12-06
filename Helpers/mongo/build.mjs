// Bundles the helper and its driver into one file in the app: App/MongoHelper/mongo-helper.js.
import * as esbuild from 'esbuild';

await esbuild.build({
  entryPoints: ['src/main.ts'],
  bundle: true,
  outfile: '../../App/MongoHelper/mongo-helper.js',
  format: 'cjs',
  platform: 'node',
  target: 'node18',
  minify: true,
  legalComments: 'linked',
  // The driver's optional parts (Kerberos, compression, client-side encryption, AWS sign-in) load only when
  // installed; the helper goes without them.
  external: ['kerberos', 'snappy', 'mongodb-client-encryption', '@mongodb-js/zstd', '@aws-sdk/credential-providers', 'gcp-metadata', 'socks', 'aws4'],
  // One copy of bson: the driver requires it and the helper imports it, which would otherwise bundle both its
  // CommonJS and its ES module builds, and a value made by one is no instance of the other's classes.
  alias: { bson: './node_modules/bson/lib/bson.cjs' },
  logLevel: 'info'
});
