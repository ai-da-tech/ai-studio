#!/bin/bash
# Builds App/MongoHelper/mongo-helper.js from Helpers/mongo: the core of the mongo-compass extension and the
# MongoDB driver in one file. Packages come pinned from package-lock.json, checked by their integrity hashes.
set -euo pipefail
cd "$(dirname "$0")/../Helpers/mongo"
npm ci --no-audit --no-fund
npx tsc --noEmit
node build.mjs
