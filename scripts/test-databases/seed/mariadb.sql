SET SESSION max_recursive_iterations = 10000;
CREATE TABLE customers (id INT AUTO_INCREMENT PRIMARY KEY, name VARCHAR(100) NOT NULL, email VARCHAR(120) UNIQUE, city VARCHAR(40), created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE products (id INT AUTO_INCREMENT PRIMARY KEY, title VARCHAR(100) NOT NULL, price DECIMAL(10,2) NOT NULL);
CREATE TABLE orders (id INT AUTO_INCREMENT PRIMARY KEY, customer_id INT, product_id INT, quantity INT NOT NULL, status VARCHAR(20) NOT NULL,
                     details JSON, ordered_at DATETIME NOT NULL,
                     FOREIGN KEY (customer_id) REFERENCES customers(id), FOREIGN KEY (product_id) REFERENCES products(id));
INSERT INTO customers (name, email, city)
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 500)
  SELECT CONCAT('Customer ', i), CONCAT('customer', i, '@example.com'), ELT(1 + i % 5, 'Moscow', 'Berlin', 'Lisbon', 'Tbilisi', 'Almaty') FROM n;
INSERT INTO products (title, price)
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 120)
  SELECT CONCAT('Product ', i), ROUND(5 + (i * 37 % 300), 2) FROM n;
INSERT INTO orders (customer_id, product_id, quantity, status, details, ordered_at)
  WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000)
  SELECT 1 + i % 500, 1 + i % 120, 1 + i % 4, ELT(1 + i % 4, 'new', 'paid', 'shipped', 'cancelled'),
         JSON_OBJECT('channel', ELT(1 + i % 3, 'web', 'app', 'phone'), 'gift', i % 9 = 0), NOW() - INTERVAL i HOUR FROM n;
CREATE VIEW revenue_by_city AS
  SELECT c.city, SUM(p.price * o.quantity) AS revenue, COUNT(*) AS orders
  FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.id = o.product_id
  WHERE o.status <> 'cancelled' GROUP BY c.city;
