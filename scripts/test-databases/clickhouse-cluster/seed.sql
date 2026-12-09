-- A replicated table on both replicas, made once on ch-r1 for the cluster, and some rows that ch-r2 fetches.
CREATE TABLE IF NOT EXISTS shop.page_views ON CLUSTER replicated
(at DateTime, page String, user UInt32)
ENGINE = ReplicatedMergeTree('/clickhouse/tables/{shard}/shop/page_views', '{replica}')
ORDER BY (page, at);
INSERT INTO shop.page_views SELECT now() - number, concat('/p/', toString(number % 50)), number % 1000 FROM numbers(50000);
