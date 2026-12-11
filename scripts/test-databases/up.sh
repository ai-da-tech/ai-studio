#!/bin/bash
# Starts the test databases on a Docker engine — AI Studio's own (Lima) when it runs, else the current docker
# context — and fills those without an init folder (Redis, SQL Server, Kafka). `up.sh stop` stops them, keeping their
# data, and AI Studio's machine too when nothing else runs on it, so its memory comes back; `up.sh down` removes them.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
own="$HOME/.ai-studio/lima/docker/sock/docker.sock"
[ -S "$own" ] && export DOCKER_HOST="unix://$own"
tools="$HOME/Library/Application Support/AI Studio/tools/docker-compose"
compose="$tools/$(cat "$tools/current" 2>/dev/null || true)/docker-compose"
[ -x "$compose" ] || compose="docker compose"
run() { if [ "$compose" = "docker compose" ]; then docker compose "$@"; else "$compose" "$@"; fi; }
cd "$here"
if [ "${1:-up}" = down ]; then run down -v; exit; fi
if [ "${1:-up}" = clickhouse-cluster ]; then
  run up -d ch-r1 ch-r2
  for i in $(seq 1 60); do
    if run exec -T ch-r2 clickhouse-client -u studio --password studio -q "SELECT count() FROM system.zookeeper WHERE path = '/'" >/dev/null 2>&1; then break; fi
    sleep 2
  done
  run exec -T ch-r1 clickhouse-client -u studio --password studio --multiquery < "$here/clickhouse-cluster/seed.sql"
  echo "ClickHouse replicas: http://studio:studio@localhost:18124 and :18125, table shop.page_views"
  exit
fi
if [ "${1:-up}" = redis-cluster ]; then
  run --profile redis-cluster up -d redis-c1 redis-c2 redis-c3 redis-c4 redis-c5 redis-c6
  sleep 2
  if ! run exec -T redis-c1 redis-cli -p 17001 cluster info | grep -q "cluster_state:ok"; then
    run exec -T redis-c1 redis-cli --cluster create 127.0.0.1:17001 127.0.0.1:17002 127.0.0.1:17003 \
      127.0.0.1:17004 127.0.0.1:17005 127.0.0.1:17006 --cluster-replicas 1 --cluster-yes >/dev/null
    for _ in $(seq 1 30); do run exec -T redis-c1 redis-cli -p 17001 cluster info | grep -q "cluster_state:ok" && break; sleep 1; done
  fi
  for i in $(seq 1 300); do echo "SET user:$i:name \"User $i\""; done | run exec -T redis-c1 redis-cli -c -p 17001 >/dev/null
  echo "Redis Cluster: redis://localhost:17001 (masters 17001–17003, replicas 17004–17006)"
  exit
fi
if [ "${1:-up}" = redis-sentinel ]; then
  run --profile redis-sentinel up -d redis-s-master redis-s-replica redis-sentinel
  echo "Redis Sentinel: redis://localhost:17201 watching shop (master 17101, replica 17102)"
  exit
fi
if [ "${1:-up}" = stop ]; then
  run --profile redis-cluster --profile redis-sentinel stop
  limactl="$HOME/Library/Application Support/AI Studio/tools/lima/$(cat "$HOME/Library/Application Support/AI Studio/tools/lima/current" 2>/dev/null || true)/bin/limactl"
  if [ -S "$own" ] && [ -x "$limactl" ] && [ -z "$(docker ps -q)" ]; then
    LIMA_HOME="$HOME/.ai-studio/lima" "$limactl" stop docker
  fi
  exit
fi
run up -d --wait --wait-timeout 300 postgres mysql mariadb mongo redis clickhouse rabbitmq kafka s3 || run up -d
run up -d sqlserver vault

echo "Filling Redis…"
run exec -T redis sh -c '
  for i in $(seq 1 200); do echo "SET user:$i:name \"User $i\""; echo "HSET session:$i user $i ip 10.0.0.$((i % 250)) ttl 3600"; done
  echo "RPUSH queue:emails a@example.com b@example.com c@example.com"
  echo "SADD tags swift kotlin go rust"
  echo "ZADD leaderboard 100 alice 85 bob 120 carol"
  echo "XADD events * kind click page /home"
  echo "SET counter 42"' | run exec -T redis redis-cli >/dev/null

echo "Waiting for SQL Server…"
for _ in $(seq 1 60); do
  if docker run --rm --network ai-studio-test-databases_default mcr.microsoft.com/mssql-tools:latest \
       /opt/mssql-tools/bin/sqlcmd -S sqlserver -U sa -P 'Studio-Pass-1' -Q "SELECT 1" >/dev/null 2>&1; then break; fi
  sleep 3
done
docker run --rm --network ai-studio-test-databases_default -v "$here/seed:/seed:ro" mcr.microsoft.com/mssql-tools:latest \
  /opt/mssql-tools/bin/sqlcmd -S sqlserver -U sa -P 'Studio-Pass-1' -i /seed/sqlserver.sql >/dev/null

echo "Filling Kafka…"
run exec -T kafka bash -c '
  for t in orders events audit; do /opt/kafka/bin/kafka-topics.sh --bootstrap-server localhost:9092 --create --if-not-exists --topic $t --partitions 3 >/dev/null; done
  for i in $(seq 1 100); do echo "{\"id\":$i,\"status\":\"paid\",\"amount\":$((i * 7 % 300))}"; done | /opt/kafka/bin/kafka-console-producer.sh --bootstrap-server localhost:9092 --topic orders >/dev/null'

echo "Filling S3…"
bash "$here/seed/s3.sh" http://127.0.0.1:19090

echo "Filling RabbitMQ…"
bash "$here/seed/rabbit.sh" http://127.0.0.1:15674

echo "Filling Vault…"
for _ in $(seq 1 30); do curl -sf http://127.0.0.1:18200/v1/sys/health >/dev/null && break; sleep 1; done
bash "$here/seed/vault.sh" http://127.0.0.1:18200

cat <<'TEXT'

Ready (user studio, password studio unless said):
  PostgreSQL  postgresql://studio:studio@localhost:15432/shop
  MySQL       mysql://studio:studio@localhost:13306/shop
  MariaDB     mysql://studio:studio@localhost:13307/shop
  MongoDB     mongodb://studio:studio@localhost:27018/?authSource=admin
  Redis       redis://localhost:16379
  ClickHouse  http://studio:studio@localhost:18123 (database shop)
  SQL Server  localhost,11433  user sa  password Studio-Pass-1  (database shop)
  Kafka       localhost:19092 (topics orders, events, audit)
  RabbitMQ    amqp://studio:studio@localhost:15673, management http://localhost:15674
  S3          http://localhost:19090 (S3Mock: any key; buckets shop-assets, logs)
TEXT
