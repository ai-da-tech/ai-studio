#!/bin/bash
# Fills the test S3 (S3Mock takes unsigned requests): folders, text, JSON, a picture, and 1 200 log files in one folder
# — more than a page of 1 000, so the S3 page loads the rest as it scrolls.
set -euo pipefail
s3=${1:-http://127.0.0.1:19090}
put() { curl -sf -X PUT -H "Content-Type: $3" --data-binary "$2" "$s3/$1" >/dev/null; }
put shop-assets/README.txt "Test assets for AI Studio's S3 page." text/plain
put shop-assets/config/settings.json '{"currency":"EUR","shipping":{"free_from":50,"countries":["DE","FR","NL"]}}' application/json
for i in $(seq 1 30); do put "shop-assets/products/$i.json" "{\"id\":$i,\"name\":\"Product $i\",\"price\":$((i * 13 % 200))}" application/json; done
curl -sf -X PUT -H "Content-Type: image/png" --data-binary @"$(dirname "$0")/../../../App/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" "$s3/shop-assets/images/logo.png" >/dev/null 2>&1 || true
for i in $(seq 1 1200); do n=$(printf %04d "$i"); put "logs/2026/12/app-$n.log" "line $i: request served in $((i % 90)) ms" text/plain & if (( i % 50 == 0 )); then wait; fi; done
wait
