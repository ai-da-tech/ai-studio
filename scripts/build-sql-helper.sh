#!/bin/bash
# Builds App/DatabaseHelper/sql-helper.js from Helpers/sql: PostgreSQL, MySQL, SQL Server, ClickHouse and Redis
# through their own drivers, in one file, with SQLHelper-LICENSES.txt beside it. Packages come pinned from
# package-lock.json, checked by their integrity hashes.
set -euo pipefail
cd "$(dirname "$0")/../Helpers/sql"
npm ci --no-audit --no-fund
npx tsc --noEmit
node build.mjs
