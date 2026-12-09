#!/bin/bash
# Fills the test Vault (dev mode keeps everything in memory, so this runs on every start): secrets in KV 2 at secret/
# with versions, one deleted, custom metadata; a read-only policy and the token `eso-reader` with it, for the test
# k3s's External Secrets Operator (scripts/test-kubernetes/external-secrets.sh).
set -euo pipefail
vault=${1:-http://127.0.0.1:18200}
call() { curl -sf -X "$1" -H "X-Vault-Token: studio" ${3:+--data "$3"} "$vault/v1/$2" >/dev/null; }
put() { call POST "secret/data/$1" "{\"data\":$2}"; }
put shop/production/postgres '{"username":"shop","password":"Xk29mPq7vLs4Rt8n","host":"pg.internal","port":"5432"}'
put shop/production/postgres '{"username":"shop","password":"Hy64nWb2cZq9Lk3e","host":"pg.internal","port":"5432"}'
put shop/production/postgres '{"username":"shop_app","password":"Tm83sFd5gJx2Wq7r","host":"pg.internal","port":"5432"}'
call POST secret/metadata/shop/production/postgres '{"custom_metadata":{"owner":"platform","rotated-by":"ai-studio"}}'
call POST secret/delete/shop/production/postgres '{"versions":[1]}'
put shop/production/stripe '{"api_key":"sk_test_demo_4eC39HqLyjWDarjt","webhook_secret":"whsec_demo123"}'
put shop/production/redis '{"url":"redis://redis.internal:6379"}'
put shop/staging/postgres '{"username":"shop","password":"staging-pass","host":"pg-staging.internal"}'
put platform/grafana '{"admin_password":"demo-grafana"}'
call PUT sys/policies/acl/eso-read '{"policy":"path \"secret/data/shop/*\" { capabilities = [\"read\"] }\npath \"secret/metadata/shop/*\" { capabilities = [\"read\", \"list\"] }"}'
call POST auth/token/create '{"id":"eso-reader","policies":["eso-read"],"no_parent":true,"ttl":"768h"}' || true
