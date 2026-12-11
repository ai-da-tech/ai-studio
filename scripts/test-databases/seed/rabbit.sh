#!/bin/bash
# Fills the test RabbitMQ through its management API: a topic exchange "shop" bound to the queues orders, emails and
# a dead-letter queue, and a few messages waiting in orders and emails. Safe to run again (declares are idempotent).
set -euo pipefail
api="${1:-http://127.0.0.1:15674}/api"
auth=(-u studio:studio -H "content-type: application/json")
for _ in $(seq 1 60); do curl -sf "${auth[@]}" "$api/overview" >/dev/null && break; sleep 2; done
put() { curl -sf "${auth[@]}" -X PUT "$api/$1" -d "$2" >/dev/null; }
post() { curl -sf "${auth[@]}" -X POST "$api/$1" -d "$2" >/dev/null; }
# Messages go in only when the queue is new, so running up.sh again doesn't pile them up.
fresh=$(curl -s -o /dev/null -w "%{http_code}" "${auth[@]}" "$api/queues/%2F/orders")
put "exchanges/%2F/shop" '{"type":"topic","durable":true}'
put "exchanges/%2F/shop.dead" '{"type":"fanout","durable":true}'
put "queues/%2F/orders.dead" '{"durable":true}'
put "queues/%2F/orders" '{"durable":true,"arguments":{"x-dead-letter-exchange":"shop.dead"}}'
put "queues/%2F/emails" '{"durable":true}'
post "bindings/%2F/e/shop/q/orders" '{"routing_key":"order.*"}'
post "bindings/%2F/e/shop/q/emails" '{"routing_key":"#.email"}'
post "bindings/%2F/e/shop.dead/q/orders.dead" '{"routing_key":""}'
if [ "$fresh" = 404 ]; then
  for i in 1 2 3 4 5; do
    post "exchanges/%2F/shop/publish" "{\"properties\":{\"content_type\":\"application/json\"},\"routing_key\":\"order.created\",\"payload\":\"{\\\"id\\\":$i,\\\"status\\\":\\\"new\\\"}\",\"payload_encoding\":\"string\"}"
  done
  post "exchanges/%2F/shop/publish" '{"properties":{},"routing_key":"welcome.email","payload":"Hello, Ann","payload_encoding":"string"}'
fi
