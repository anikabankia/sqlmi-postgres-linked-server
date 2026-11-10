# Querying PostgreSQL from Azure SQL Managed Instance

A deployable, end-to-end reference for the **SQL Server gateway VM** workaround that lets
Azure SQL Managed Instance query Azure Database for PostgreSQL through linked servers.

Azure SQL Managed Instance supports linked servers **only to SQL Server and SQL MI**.
There is no native PostgreSQL (or other heterogeneous) linked server on MI, and the
product group has stated this is a **permanent product gap**. It will not be funded.
Customers who depend on it have two options:

1. **Rearchitect** to remove the linked-server dependency. This is the long-term
   recommendation. Options include moving the data with ADF, Fabric, or CDC; reading
   from the app tier; or consolidating onto one engine.
2. **Use the documented workaround**: a SQL Server VM acting as a "gateway" between MI
   and PostgreSQL. This lab builds the workaround.

Source: [Using heterogeneous linked servers from Azure SQL MI](https://techcommunity.microsoft.com/blog/modernizationbestpracticesblog/using-heterogeneous-linked-servers-from-azure-sql-mi/3074530)
(Modernization Best Practices blog).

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

Prerequisites: Terraform >= 1.5 and the Azure CLI, signed in (`az login`) to the target subscription.

```bash
cd terraform
terraform init
terraform apply -var 'region=westus2'
terraform output next_steps
terraform output -raw admin_password
```

The deploy takes about 60 minutes and is dominated by the new MI. A new
General Purpose MI is billed by the hour, so destroy the lab when you finish
(`terraform destroy` from `terraform/`). Deleting the MI's virtual cluster can make the destroy take
a while.

## Verify

Use Bastion to RDP to the gateway VM. From the VM, connect SSMS to the MI FQDN
as `miadmin` and run [`sql/demo_queries.sql`](sql/demo_queries.sql), which covers:

- Four-part names and synonyms
- A local join vs. a pushdown view, with timings
- Nested `OPENQUERY`
- The reason filters don't reach PostgreSQL
- The MI error you get if you try MSDASQL directly, which demonstrates the gap

## Caveats to tell the customer

- **Two hops add latency.** Large result sets suffer most. Push joins and aggregates
  down to PostgreSQL with views or nested `OPENQUERY` on the gateway.
- **The gateway is a new single point of failure** that you have to patch, license
  (Standard), monitor, and make highly available. Plan for it.
- **Authentication** in the article was tested with SQL auth only. This lab also uses
  SQL auth.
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
