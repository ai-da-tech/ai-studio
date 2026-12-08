IF DB_ID('shop') IS NULL CREATE DATABASE shop;
GO
USE shop;
GO
IF OBJECT_ID('dbo.orders') IS NULL
BEGIN
  CREATE TABLE dbo.customers (id INT IDENTITY PRIMARY KEY, name NVARCHAR(100) NOT NULL, email NVARCHAR(120), city NVARCHAR(40));
  CREATE TABLE dbo.orders (id INT IDENTITY PRIMARY KEY, customer_id INT REFERENCES dbo.customers(id), amount DECIMAL(10,2), status NVARCHAR(20), ordered_at DATETIME2);
  ;WITH n AS (SELECT TOP 500 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
  INSERT INTO dbo.customers (name, email, city)
    SELECT CONCAT('Customer ', i), CONCAT('customer', i, '@example.com'), CHOOSE(1 + i % 5, 'Moscow', 'Berlin', 'Lisbon', 'Tbilisi', 'Almaty') FROM n;
  ;WITH n AS (SELECT TOP 5000 ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) AS i FROM sys.all_objects a CROSS JOIN sys.all_objects b)
  INSERT INTO dbo.orders (customer_id, amount, status, ordered_at)
    SELECT 1 + i % 500, 5 + (i * 37) % 300, CHOOSE(1 + i % 4, 'new', 'paid', 'shipped', 'cancelled'), DATEADD(HOUR, -i, SYSDATETIME()) FROM n;
END
GO
