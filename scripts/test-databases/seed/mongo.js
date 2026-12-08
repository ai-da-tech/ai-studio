const shop = db.getSiblingDB("shop");
const cities = ["Moscow", "Berlin", "Lisbon", "Tbilisi", "Almaty"];
shop.customers.insertMany(Array.from({ length: 500 }, (_, i) => ({
  _id: i + 1, name: `Customer ${i + 1}`, email: `customer${i + 1}@example.com`, city: cities[i % 5],
  address: { street: `${i + 1} Main St`, zip: String(10000 + i) }, tags: i % 3 === 0 ? ["vip"] : [], createdAt: new Date(Date.now() - i * 86400000)
})));
shop.orders.insertMany(Array.from({ length: 5000 }, (_, i) => ({
  customerId: 1 + (i % 500), items: [{ sku: `P-${1 + (i % 120)}`, quantity: 1 + (i % 4), price: NumberDecimal(String(5 + (i * 37) % 300)) }],
  status: ["new", "paid", "shipped", "cancelled"][i % 4], channel: ["web", "app", "phone"][i % 3], orderedAt: new Date(Date.now() - i * 3600000)
})));
shop.orders.createIndex({ customerId: 1, orderedAt: -1 });
shop.events.insertMany(Array.from({ length: 300 }, (_, i) => ({ kind: ["click", "view", "buy"][i % 3], at: new Date(Date.now() - i * 60000), payload: { page: `/p/${i % 40}` } })));
db.getSiblingDB("analytics").daily.insertMany(Array.from({ length: 60 }, (_, i) => ({ day: new Date(Date.now() - i * 86400000), visits: 1000 + i * 13 })));
