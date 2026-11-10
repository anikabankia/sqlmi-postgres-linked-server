/*
  SQL MI -> gateway VM -> PostgreSQL : demo queries
  Run on the MANAGED INSTANCE as an Entra principal that has a login there (MI is Entra-only).
  Objects created by the lab:
    MI       : linked server PGGATEWAY, database LinkedServerDemo, synonyms dbo.pg_*
    Gateway  : linked server PG_LAB (MSDASQL -> DSN PGLAB), database PgGateway, views pg.*
    Postgres : database labdb, tables public.customers (5 rows), public.orders (5000 rows)
*/
USE LinkedServerDemo;
GO

-------------------------------------------------------------------------------
-- 0. Proof of the gap. MI accepts the DEFINITION of a non-SQL Server linked
--    server, but every query fails: MI has no PostgreSQL ODBC driver or OLE DB
--    provider and none can be installed. Observed on MI (see evidence/):
--      MSDASQL -> "Data source name not found and no default driver specified"
--      PGNP    -> "The OLE DB provider "PGNP" has not been registered."
-------------------------------------------------------------------------------
-- EXEC sp_addlinkedserver @server = N'PG_DIRECT', @srvproduct = N'PostgreSQL',
--      @provider = N'MSDASQL', @datasrc = N'PGLAB';
-- SELECT * FROM OPENQUERY(PG_DIRECT, 'SELECT 1');   -- fails
-- EXEC sp_dropserver N'PG_DIRECT', 'droplogins';

-------------------------------------------------------------------------------
-- 1. Four-part names (what the article describes)
-------------------------------------------------------------------------------
SELECT TOP (10) * FROM PGGATEWAY.PgGateway.pg.customers;

-------------------------------------------------------------------------------
-- 2. Synonyms: apps see local-looking names, the hop is hidden.
--    Swapping the target later (rearchitecture) is a synonym change, not an app change.
-------------------------------------------------------------------------------
SELECT c.name, COUNT(*) AS orders
FROM dbo.pg_customers AS c
JOIN dbo.pg_orders    AS o ON o.customer_id = c.customer_id
GROUP BY c.name
ORDER BY orders DESC;

-------------------------------------------------------------------------------
-- 3. Performance: local join vs. pushdown. Compare with STATISTICS TIME/IO.
--    3a pulls ALL 5000 orders across two hops, then joins/aggregates on MI.
--    3b uses the pre-aggregated view: PostgreSQL does the work, 5 rows return.
-------------------------------------------------------------------------------
SET STATISTICS TIME ON;

-- 3a. Join on MI (pull everything)
SELECT c.customer_id, c.name, COUNT(*) AS order_count, SUM(o.amount) AS total_amount
FROM dbo.pg_customers AS c
JOIN dbo.pg_orders    AS o ON o.customer_id = c.customer_id
GROUP BY c.customer_id, c.name;

-- 3b. Pushdown view (aggregate in PostgreSQL)
SELECT * FROM dbo.pg_customer_order_totals;

SET STATISTICS TIME OFF;

-------------------------------------------------------------------------------
-- 4. Nested OPENQUERY: ad hoc pushdown without creating a view on the gateway.
--    Caller must know BOTH linked server names (the article's caveat) and the
--    quoting doubles at each level.
-------------------------------------------------------------------------------
SELECT *
FROM OPENQUERY(PGGATEWAY,
  'SELECT * FROM OPENQUERY(PG_LAB,
     ''SELECT city, count(*)::int AS customers FROM public.customers GROUP BY city'')');

-------------------------------------------------------------------------------
-- 5. Filter predicate: it never reaches PostgreSQL. MI may remote the WHERE to
--    the gateway, but the gateway view is an OPENQUERY with a fixed query text,
--    so the gateway still fetches every order from PostgreSQL and filters there.
--    For selective queries, use nested OPENQUERY (section 4) or a purpose-built
--    view on the gateway.
-------------------------------------------------------------------------------
SELECT * FROM dbo.pg_orders WHERE order_date >= DATEADD(day, -7, CAST(GETDATE() AS date));

-------------------------------------------------------------------------------
-- 6. Inventory: what is linked where
-------------------------------------------------------------------------------
SELECT name, product, provider, data_source, is_rpc_out_enabled FROM sys.servers WHERE is_linked = 1;
EXEC sp_linkedservers;
