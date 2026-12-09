# Test databases

Every database the Databases page speaks, plus Kafka, RabbitMQ and an S3, each with a little data (a `shop` with customers,
products and 5 000 orders; 200 000 events in ClickHouse; keys of every type in Redis; topics in Kafka), on AI Studio's
own Docker engine when it runs, else on the current docker context.

    bash scripts/test-databases/up.sh        # start and fill
    bash scripts/test-databases/up.sh stop   # stop, keeping the data; AI Studio's machine too when nothing else runs on it
    bash scripts/test-databases/up.sh down   # stop and remove, data included

In AI Studio: Edit Project → MCP Servers → import this folder's `.mcp.json` — eight servers, read-only, named `test-…`.
RabbitMQ comes from the catalog: management URL `http://localhost:15674`, user and password `studio`.

| Database   | Where                     | User / password       |
|------------|---------------------------|-----------------------|
| PostgreSQL | localhost:15432, `shop`   | studio / studio       |
| MySQL      | localhost:13306, `shop`   | studio / studio       |
| MariaDB    | localhost:13307, `shop`   | studio / studio       |
| SQL Server | localhost:11433, `shop`   | sa / Studio-Pass-1    |
| ClickHouse | http://localhost:18123    | studio / studio       |
| MongoDB    | localhost:27018           | studio / studio (authSource admin) |
| MongoDB replica set | localhost:27019 (rs0, `?directConnection=true`) | no users — for the oplog and profiler |
| MongoDB sharded   | localhost:27020 (mongos; shards shard1, shard2) | no users — for the Sharding page |
| MongoDB three members | localhost:27021–27023 (rs1; 27024 a spare outside the set) | no users — for the Replica Set page |
| PostgreSQL primary / standby | localhost:15433 / 15434, `shop` | studio / studio — streaming through slot standby1 |
| MySQL source / replica | localhost:13308 / 13309, `shop` | root / studio — the replica follows by GTID |
| ClickHouse replicas | http://localhost:18124 / 18125 | studio / studio — `up.sh clickhouse-cluster`: Keeper in ch-r1, cluster `replicated`, table `shop.page_views` |
| Redis Cluster | redis://localhost:17001 | no password — `up.sh redis-cluster`: masters 17001–17003, replicas 17004–17006, keys `user:*` across the slots |
| Redis Sentinel | redis://localhost:17201 | no password — `up.sh redis-sentinel`: sentinel watching `shop`, master 17101, replica 17102 |
| Vault (dev) | http://localhost:18200    | token `studio`; KV 2 at `secret/`, in memory — `seed/vault.sh` fills it again after a restart; token `eso-reader` reads `secret/shop/*` |
| Redis      | localhost:16379           | —                     |
| Kafka      | localhost:19092           | —                     |
| RabbitMQ   | amqp :15673, web :15674   | studio / studio       |
| S3         | http://localhost:19090    | any key (S3Mock)      |

SQL Server is Azure SQL Edge: SQL Server 2022 doesn't start under emulation on Apple silicon.
