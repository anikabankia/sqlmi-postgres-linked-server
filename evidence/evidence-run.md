## Evidence run: 2026-11-10 22:03 UTC

All queries were executed on **Azure SQL Managed Instance** `milab-mi-8hjdp.55624f36455d.database.windows.net`, database `LinkedServerDemo`, authenticated with Microsoft Entra (the instance is Entra-only).

### 1. This is Azure SQL Managed Instance

```sql
SELECT @@SERVERNAME AS server_name,
         SERVERPROPERTY('EngineEdition') AS engine_edition,  -- 8 = Azure SQL Managed Instance
         SERVERPROPERTY('Edition')       AS edition,
         SERVERPROPERTY('ProductVersion') AS product_version
```

| server_name | engine_edition | edition | product_version |
|---|---|---|---|
| milab-mi-8hjdp.55624f36455d.database.windows.net | 8 | SQL Azure | 12.0.2000.8 |

### 2. Linked servers defined on MI

```sql
SELECT name, product, provider, data_source, is_rpc_out_enabled
  FROM sys.servers WHERE is_linked = 1
```

| name | product | provider | data_source | is_rpc_out_enabled |
|---|---|---|---|---|
| PGGATEWAY |  | MSOLEDBSQL | 10.70.1.10 | True |

### 3. The product gap: MI cannot query PostgreSQL directly

MI accepts a linked server *definition* for a non-SQL Server provider, but any query against it fails. A SQL-auth login mapping is supplied so authentication is not the blocker.

| Attempt | sp_addlinkedserver + sp_addlinkedsrvlogin | SELECT via OPENQUERY |
|---|---|---|
| MSDASQL (ODBC) with DSN | Succeeded | Fails: Cannot initialize the data source object of OLE DB provider "MSDASQL" for linked server "PG_DIRECT". OLE DB provider "MSDASQL" for linked server "PG_DIRECT" returned message "[Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified". |
| MSDASQL (ODBC) with driver connection string | Succeeded | Fails: Cannot initialize the data source object of OLE DB provider "MSDASQL" for linked server "PG_DIRECT". OLE DB provider "MSDASQL" for linked server "PG_DIRECT" returned message "[Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified". |
| PostgreSQL OLE DB provider (PGNP) | Succeeded | Fails: The OLE DB provider "PGNP" has not been registered. |

### 4. The backend really is PostgreSQL (nested OPENQUERY through both hops)

```sql
SELECT *
  FROM OPENQUERY(PGGATEWAY,
    'SELECT * FROM OPENQUERY(PG_LAB, ''SELECT version() AS postgres_version, current_database() AS db, inet_server_addr()::text AS pg_server_ip'')')
```

| postgres_version | db | pg_server_ip |
|---|---|---|
| PostgreSQL 16.15 on x86_64-pc-linux-gnu, compiled by gcc (GCC) 13.2.0, 64-bit | labdb | 10.70.2.4/32 |

### 5. Four-part name through the gateway

```sql
SELECT TOP (5) * FROM PGGATEWAY.PgGateway.pg.customers ORDER BY customer_id
```

| customer_id | name | city | created_at |
|---|---|---|---|
| 1 | Contoso | Seattle | 11/10/2026 21:47:42 |
| 2 | Fabrikam | Atlanta | 11/10/2026 21:47:42 |
| 3 | Northwind | Boston | 11/10/2026 21:47:42 |
| 4 | Tailspin | Dallas | 11/10/2026 21:47:42 |
| 5 | Woodgrove | Chicago | 11/10/2026 21:47:42 |

### 6. Synonyms: app-friendly local names, joined on MI

```sql
SELECT c.city, COUNT(*) AS orders, SUM(o.amount) AS total_amount
  FROM dbo.pg_customers AS c
  JOIN dbo.pg_orders    AS o ON o.customer_id = c.customer_id
  GROUP BY c.city
  ORDER BY c.city
```

| city | orders | total_amount |
|---|---|---|
| Atlanta | 1000 | 242026.75 |
| Boston | 1000 | 250755.48 |
| Chicago | 1000 | 246229.05 |
| Dallas | 1000 | 243525.05 |
| Seattle | 1000 | 250444.45 |

### 7. Pushdown view: join + aggregate executed inside PostgreSQL

```sql
SELECT * FROM dbo.pg_customer_order_totals ORDER BY customer_id
```

| customer_id | name | city | order_count | total_amount |
|---|---|---|---|---|
| 1 | Contoso | Seattle | 1000 | 250444.45 |
| 2 | Fabrikam | Atlanta | 1000 | 242026.75 |
| 3 | Northwind | Boston | 1000 | 250755.48 |
| 4 | Tailspin | Dallas | 1000 | 243525.05 |
| 5 | Woodgrove | Chicago | 1000 | 246229.05 |

### 8. Latency (milliseconds, measured from the client, warm)

| Query | Run 1 | Run 2 | Run 3 |
|---|---:|---:|---:|
| Join on MI (pulls all 5,000 orders over both hops) | 146 | 146 | 133 |
| Pushdown view (5 rows cross the wire) | 18 | 17 | 18 |
| Single-row lookup via nested OPENQUERY | 13 | 13 | 13 |

