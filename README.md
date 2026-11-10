# Querying PostgreSQL from Azure SQL Managed Instance

A deployable, end-to-end reference for the **SQL Server gateway VM** workaround that lets
Azure SQL Managed Instance query Azure Database for PostgreSQL through linked servers.

Azure SQL Managed Instance can query linked servers **only on SQL Server and SQL MI**.
There is no native PostgreSQL (or other heterogeneous) linked server on MI, and this is
a **permanent product gap**. If your application depends on one, you have two options:

1. **Rearchitect** to remove the linked-server dependency. This is the long-term
   recommendation. Options include moving the data with ADF, Fabric, or CDC; reading
   from the app tier; or consolidating onto one engine.
2. **Use the documented workaround**: a SQL Server VM acting as a "gateway" between MI
   and PostgreSQL. This lab builds the workaround.

Source: [Using heterogeneous linked servers from Azure SQL MI](https://techcommunity.microsoft.com/blog/modernizationbestpracticesblog/using-heterogeneous-linked-servers-from-azure-sql-mi/3074530)
(Modernization Best Practices blog).

## Results (tested 10 November 2026)

This repo was deployed end to end in Azure (centralus) and the results below were captured
on SQL MI itself. The full report is in [`evidence/evidence-run.md`](evidence/evidence-run.md);
setup logs are in [`evidence/setup-output.txt`](evidence/setup-output.txt).

**A direct PostgreSQL linked server on MI does not work.** MI accepts the definition, but
every query fails, even with a valid SQL login mapping:

| Provider tried on MI | Error on `SELECT ... FROM OPENQUERY(...)` |
|---|---|
| MSDASQL (ODBC), DSN or driver connection string | `[Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified` |
| PostgreSQL OLE DB provider (PGNP) | `The OLE DB provider "PGNP" has not been registered.` |

**The gateway workaround works.** From SQL MI, through the gateway VM, to PostgreSQL 16:

| Check on SQL MI | Result |
|---|---|
| `SERVERPROPERTY('EngineEdition')` | `8` (Azure SQL Managed Instance) |
| `SELECT version()` on the backend through both hops | `PostgreSQL 16.15 on x86_64-pc-linux-gnu` |
| `SELECT COUNT(*) FROM dbo.pg_orders` (synonym, four-part name) | `5000`, matching the rows seeded in PostgreSQL |
| Join on MI vs. pushdown view in PostgreSQL | Identical totals per customer |

Latency, measured from inside the VNet (warm, milliseconds, 3 runs):

| Query | Run 1 | Run 2 | Run 3 |
|---|---:|---:|---:|
| Join on MI (pulls all 5,000 orders over both hops) | 146 | 146 | 133 |
| Pushdown view (join + aggregate in PostgreSQL, 5 rows return) | 18 | 17 | 18 |
| Single-row lookup via nested `OPENQUERY` | 13 | 13 | 13 |

Pushing work down to PostgreSQL is about 8x faster here than joining on MI, and the gap
grows with data volume.

## Architecture

```
            VNet 10.70.0.0/16
 ┌──────────────────────────────────────────────────────────────────────────┐
 │  mi-subnet          gateway-subnet                  pg-subnet            │
 │  ┌──────────┐ TDS   ┌──────────────────────────┐ 5432 ┌───────────────┐  │
 │  │ SQL MI   │──────▶│ SQL Server 2022 VM       │─────▶│ PostgreSQL    │  │
 │  │ GP Gen5  │ 1433  │  psqlODBC x64 + DSN PGLAB│ TLS  │ Flexible      │  │
 │  │          │       │  linked srv PG_LAB       │      │ (private)     │  │
 │  │ PGGATEWAY│       │   (MSDASQL)              │      │ db labdb      │  │
 │  │ synonyms │       │  db PgGateway, views pg.*│      └───────────────┘  │
 │  └──────────┘       └──────────────────────────┘                         │
 │                          ▲ RDP via Azure Bastion                         │
 └──────────────────────────────────────────────────────────────────────────┘
```

| Hop | From | To | Provider | Login |
|---|---|---|---|---|
| 1 | SQL MI (`PGGATEWAY`) | Gateway VM `10.70.1.10:1433` | MSOLEDBSQL | `mi_link` (db_datareader on `PgGateway` only) |
| 2 | Gateway VM (`PG_LAB`) | PostgreSQL `:5432`, sslmode=require | MSDASQL → System DSN `PGLAB` | `pgadmin` |

## What it builds

- VNet with a delegated MI subnet (with an NSG and a route table), a gateway subnet
  (with a NAT gateway for the driver download), a delegated PostgreSQL subnet, and
  Azure Bastion
- Azure SQL Managed Instance, General Purpose Gen5 (`mi_vcores`, default 4), with
  32 GB of storage and LRS backups
- Azure Database for PostgreSQL Flexible Server (`pg_version`, B1ms), private
  access only, with a private DNS zone
- SQL Server 2022 VM (Developer or Standard), registered with the SQL IaaS
  extension. Registration enables TCP 1433, mixed-mode auth, and a SQL sysadmin
  login.
- With `configure_in_guest` (the default), two Run Commands wire the workaround
  end to end:
  - `scripts/gateway_setup.ps1` does the following:
    - Installs psqlODBC and creates the System DSN.
    - Creates the `PG_LAB` linked server.
    - Seeds `customers` (5 rows) and `orders` (5,000 rows) in PostgreSQL.
    - Creates the `PgGateway.pg.*` views, including a pushdown aggregate view.
    - Creates the `mi_link` login.
  - `scripts/mi_link.ps1` does the following:
    - Creates the `PGGATEWAY` linked server on MI.
    - Creates the `LinkedServerDemo` database with `dbo.pg_*` synonyms.
    - Runs a smoke test through both hops.

Set `configure_in_guest=false` to deploy only the infrastructure. You can then follow
the article by hand as a workshop.

## Parameters

| Parameter | Default | Notes |
|---|---|---|
| `region` | centralus | |
| `size` | Small | Gateway VM: E2s/E4s/E8s v5 |
| `mi_vcores` | 4 | 4 / 8 / 16 / 24 / 32 |
| `pg_version` | 16 | 14 / 15 / 16 / 17 |
| `gateway_edition` | developer | developer / standard (the article used Standard) |
| `configure_in_guest` | true | false = infrastructure only |

## Deploy

Prerequisites: Terraform >= 1.5 and the Azure CLI, signed in (`az login`) to the target
subscription.

```bash
cd terraform
terraform init
terraform apply            # optional: -var 'region=westus2' -var 'pg_version=17'
```

Creation times in this test: Azure Bastion 28 minutes, SQL MI 9 minutes, PostgreSQL
6 minutes, gateway VM and SQL IaaS registration about 5 minutes, and the in-guest
linked server setup under 2 minutes. Many of these run in parallel. A new MI can take
considerably longer in some regions. MI is billed by the hour, so run `terraform destroy` from `terraform/` when you
are done.

## Verify

`terraform output next_steps` prints the exact command. It runs
[`scripts/Collect-Evidence.ps1`](scripts/Collect-Evidence.ps1) on the gateway VM, which
connects to MI and executes every check there:

```bash
az vm run-command invoke -g <rg> -n <gateway-vm> --command-id RunPowerShellScript   --scripts @scripts/Collect-Evidence.ps1   --parameters "MiHost=<mi fqdn>" "ClientId=<gateway identity client id>" "PgHost=<postgres fqdn>"
```

The full Markdown report is written to `C:\sqlmi-pg-demo\evidence.md` on the VM. Run
Command returns only the last 4 KB of output.

To explore interactively, connect to the gateway VM with Bastion and use
[`sql/demo_queries.sql`](sql/demo_queries.sql) on MI. It covers four-part names, synonyms,
pushdown vs. local joins, nested `OPENQUERY`, and the direct-link failure. The MI is
**Entra-only**, so you need an Entra principal with a login on MI. The lab's Entra admin
is the gateway VM's managed identity.

## Considerations

- **Two hops add latency.** Large result sets suffer most. Push joins and aggregates
  down to PostgreSQL with views or nested `OPENQUERY` on the gateway.
- **The gateway is a new single point of failure** that you have to patch, license
  (Standard), monitor, and make highly available. Plan for it.
- **Authentication.** The MI is **Entra-only** (no SQL logins). Its Entra admin is a
  managed identity on the gateway VM, which the setup scripts use. Entra-only on MI
  does not affect the linked servers: each hop authenticates with a SQL login that
  is defined on the *target* (the gateway SQL Server, then PostgreSQL). The article
  tested SQL auth only; Entra auth for the hops themselves was not tested here.
- **Writes and distributed transactions** across both hops are not part of this
  pattern. Treat it as read-oriented.
- The gateway's SQL Server cert is self-signed in the lab
  (`TrustServerCertificate=yes` on MI's provider string). Use a CA-issued cert in
  production.
- This is a bridge, not a destination. The product gap is permanent, so pair the
  workaround with a rearchitecture plan.

## Repository layout

| Path | Purpose |
|---|---|
| `terraform/` | Azure infrastructure plus the Run Commands that wire both hops |
| `scripts/gateway_setup.ps1` | Gateway VM: psqlODBC, DSN, `PG_LAB` linked server, sample data, views, `mi_link` login |
| `scripts/mi_link.ps1` | SQL MI: `PGGATEWAY` linked server, `LinkedServerDemo` database, synonyms, smoke test |
| `sql/demo_queries.sql` | Walkthrough queries to run on MI |
| `evidence/` | Results captured from a real deployment |
