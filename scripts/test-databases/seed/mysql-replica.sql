-- The replica follows mysql-source by GTID; it retries until the source is up.
CHANGE REPLICATION SOURCE TO SOURCE_HOST = 'mysql-source', SOURCE_USER = 'root', SOURCE_PASSWORD = 'studio',
    SOURCE_AUTO_POSITION = 1, GET_SOURCE_PUBLIC_KEY = 1, SOURCE_CONNECT_RETRY = 5;
START REPLICA;
