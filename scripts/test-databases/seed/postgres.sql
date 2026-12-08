CREATE TABLE customers (id serial PRIMARY KEY, name text NOT NULL, email text UNIQUE, city text, created_at timestamptz DEFAULT now());
CREATE TABLE products (id serial PRIMARY KEY, title text NOT NULL, price numeric(10,2) NOT NULL, tags text[]);
CREATE TABLE orders (id serial PRIMARY KEY, customer_id int REFERENCES customers(id), product_id int REFERENCES products(id),
                     quantity int NOT NULL, status text NOT NULL, details jsonb, ordered_at timestamptz NOT NULL);
INSERT INTO customers (name, email, city)
  SELECT 'Customer ' || i, 'customer' || i || '@example.com', (ARRAY['Moscow','Berlin','Lisbon','Tbilisi','Almaty'])[1 + i % 5]
  FROM generate_series(1, 500) i;
INSERT INTO products (title, price, tags)
  SELECT 'Product ' || i, round((random() * 300 + 5)::numeric, 2), ARRAY['tag' || (i % 7), 'tag' || (i % 3)]
  FROM generate_series(1, 120) i;
INSERT INTO orders (customer_id, product_id, quantity, status, details, ordered_at)
  SELECT 1 + i % 500, 1 + i % 120, 1 + i % 4, (ARRAY['new','paid','shipped','cancelled'])[1 + i % 4],
         jsonb_build_object('channel', (ARRAY['web','app','phone'])[1 + i % 3], 'gift', i % 9 = 0),
         now() - (i || ' hours')::interval
  FROM generate_series(1, 5000) i;
CREATE VIEW revenue_by_city AS
  SELECT c.city, sum(p.price * o.quantity) AS revenue, count(*) AS orders
  FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.id = o.product_id
  WHERE o.status <> 'cancelled' GROUP BY c.city;
