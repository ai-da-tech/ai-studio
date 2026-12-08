CREATE TABLE IF NOT EXISTS shop.events (at DateTime, kind LowCardinality(String), user_id UInt32, page String, duration_ms UInt32)
  ENGINE = MergeTree ORDER BY (kind, at);
INSERT INTO shop.events SELECT now() - number * 7, ['click', 'view', 'buy'][1 + number % 3], number % 5000, concat('/p/', toString(number % 40)), number % 2000
  FROM numbers(200000);
CREATE TABLE IF NOT EXISTS shop.orders (id UInt32, customer_id UInt32, amount Decimal(10, 2), status LowCardinality(String), ordered_at DateTime)
  ENGINE = MergeTree ORDER BY ordered_at;
INSERT INTO shop.orders SELECT number, number % 500, 5 + (number * 37) % 300, ['new', 'paid', 'shipped', 'cancelled'][1 + number % 4], now() - number * 3600
  FROM numbers(5000);
