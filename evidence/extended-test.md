## Extended validation: 2026-11-15 19:52 UTC

SQL MI `<mi-name>.<dns-zone>.database.windows.net` (Entra-only, queried as the gateway VM's managed identity) -> gateway SQL Server `10.70.1.10` (edition: Standard Edition (64-bit), version 16.0.4255.1) -> PostgreSQL via linked server PG_LAB.

### Test 1: MI linked server definitions (all with default server options, `rpc out` off)

| Variant on MI | Definition | Four-part `COUNT(*)` from `pg.orders` | Nested `OPENQUERY` (`SELECT version()`) |
|---|---|---|---|
| A. "SQL Server" server type (as in SSMS) | created | OK: 5000 | OK: PostgreSQL 16.15 |
| B. MSOLEDBSQL, no provider string (this repo) | created | OK: 5000 | OK: PostgreSQL 16.15 |
| C. SQLNCLI, no provider string | Fails: Provider 'SQLNCLI' is no longer supported. Please use MSOLEDBSQL provider instead. (https://go.microsoft.com/fwlink/?linkid=2206241&clcid=0x409) | Fails: Could not find server 'T_SQLNCLI' in sys.servers. Verify that the correct server name was specified. If necessary, execute the stored procedure sp_addlinkedserver to add the server to sys.servers. | Fails: Could not find server 'T_SQLNCLI' in sys.servers. Verify that the correct server name was specified. If necessary, execute the stored procedure sp_addlinkedserver to add the server to sys.servers. |
| D. MSOLEDBSQL + Encrypt=yes;TrustServerCertificate=yes (earlier version of this repo) | created | OK: 5000 | OK: PostgreSQL 16.15 |

### Test 2: `rpc out` on MI linked server `PGGATEWAY`

| `rpc out` | Synonym `COUNT(*)` | Pushdown view | Nested `OPENQUERY` | `EXEC ... AT PGGATEWAY` |
|---|---|---|---|---|
| true | OK: 5000 | OK: 5 | OK: 10 | OK: 1 |
| false | OK: 5000 | OK: 5 | OK: 10 | Fails: Server 'PGGATEWAY' is not configured for RPC. |

`rpc out` on PGGATEWAY left at: **false**

### Test 3: `rpc out` on gateway linked server `PG_LAB` (reads from MI)

| `rpc out` on PG_LAB | Synonym `COUNT(*)` from MI | Nested `OPENQUERY` from MI | `EXEC ... AT PG_LAB` on gateway |
|---|---|---|---|
| false | OK: 5000 | OK: 1 | Fails: Server 'PG_LAB' is not configured for RPC. |
| true | OK: 5000 | OK: 1 | OK: 1 |

### Test 4: table-valued functions on the gateway (the article's alternative to views)

| Call from MI | Result |
|---|---|
| `SELECT COUNT(*) FROM PGGATEWAY.PgGateway.pg.fn_customer_totals()` | Fails: Remote table-valued function calls are not allowed. |
| `SELECT COUNT(*) FROM OPENQUERY(PGGATEWAY, 'SELECT * FROM PgGateway.pg.fn_customer_totals()')` | OK: 5 |
| `SELECT COUNT(*) FROM OPENQUERY(PGGATEWAY, 'SELECT * FROM PgGateway.pg.fn_orders_for(3)')` | OK: 1000 |

### Test 5: where a `WHERE` filter is applied

Rows actually moved by each remote operator, from actual execution plans (`SET STATISTICS XML ON`).

| Query | Runs on | Rows returned | Remote operators (actual rows) |
|---|---|---|---|
| `SELECT order_id, amount FROM dbo.pg_orders WHERE order_id <= 10` | SQL MI | 10 | Remote Query, actual rows 10, RemoteQuery: SELECT "Tbl1002"."order_id" "Col1005","Tbl1002"."amount" "Col1006" FROM "PgGateway"."pg"."orders" "Tbl1002" WHERE "Tbl1002"."order_id"<=(10) |
| `SELECT order_id, amount FROM pg.orders WHERE order_id <= 10` | Gateway | 10 | Remote Scan, actual rows 5000, RemoteScan of SELECT order_id, customer_id, amount, order_date FROM public.orders |
| `SELECT order_id, amount FROM OPENQUERY(PGGATEWAY, 'SELECT * FROM OPENQUERY(PG_LAB, ''SELECT order_id, amount FROM public.orders WHERE order_id <= 10'')')` | SQL MI | 10 | Remote Scan, actual rows 10, RemoteScan of SELECT * FROM OPENQUERY(PG_LAB, 'SELECT order_id, amount FROM public.orders WHERE order_id <= 10') |

### Test 6: data volume, join on MI vs. pushdown view

Same aggregate (orders and total amount per customer, 5 customers), timed from the gateway VM to SQL MI, 1 warm-up + 3 runs, median shown.

| Rows in PostgreSQL | Join/aggregate on MI (ms) | Pushdown view (ms) | Ratio | Totals identical |
|---:|---:|---:|---:|---|
| 5,000 | 148 | 21 | 7.0x | True |
| 50,000 | 1269 | 33 | 38.5x | True |
| 500,000 | 12509 | 224 | 55.8x | True |

### Test 7: cost of each hop (baseline direct to PostgreSQL)

The same PostgreSQL query is run three ways, all timed from the gateway VM over already-open connections: directly against PostgreSQL over ODBC (DSN `PGLAB`, no linked server), from the gateway SQL Server through `PG_LAB` (one hop), and from SQL MI through `PGGATEWAY` and `PG_LAB` (two hops, nested `OPENQUERY`). 1 warm-up + 5 runs, median in ms.

| Query (runs in PostgreSQL) | Rows | Direct to PostgreSQL | Gateway -> PostgreSQL (1 hop) | MI -> gateway -> PostgreSQL (2 hops) | Added by the 2 hops |
|---|---:|---:|---:|---:|---:|
| Single-row lookup | 1 | 1 | 2 | 14 | +13 |
| Aggregate per customer (pushdown) | 5 | 2 | 5 | 16 | +14 |
| All orders (5,000 rows) | 5,000 | 26 | 128 | 137 | +111 |

### Cleanup

- OK: rpc out on PGGATEWAY set to false
- OK: rpc out on PG_LAB set to true
- OK: DROP FUNCTION IF EXISTS pg.fn_customer_totals;
- OK: DROP FUNCTION IF EXISTS pg.fn_orders_for;
- OK: DROP VIEW IF EXISTS pg.orders_scale;
- OK: DROP VIEW IF EXISTS pg.orders_scale_totals;
- OK: EXEC (N'DROP TABLE IF EXISTS public.orders_scale') AT PG_LAB;
- PGGATEWAY rpc out now: 0; PG_LAB rpc out now: 1
- Test linked servers left on MI: 0

