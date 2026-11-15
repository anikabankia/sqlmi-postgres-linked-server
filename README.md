# Querying PostgreSQL from Azure SQL Managed Instance

A deployable, end-to-end reference for the **SQL Server gateway VM** workaround that lets
Azure SQL Managed Instance query Azure Database for PostgreSQL through linked servers.

> **Based on guidance from the Microsoft Data SQL Ninja Engineering team.**
> This repo implements and validates the approach documented in
> [**Using heterogeneous linked servers from Azure SQL MI**](https://techcommunity.microsoft.com/blog/modernizationbestpracticesblog/using-heterogeneous-linked-servers-from-azure-sql-mi/3074530)
> (Modernization Best Practices and Reusable Assets blog, Microsoft Tech Community).
> The article covers Oracle, Teradata and PostgreSQL sources; this repo automates the
> PostgreSQL case end to end. [docs/architecture.md](docs/architecture.md#8-mapping-to-the-ninja-team-article)
> maps every step of the article to the code here.

Azure SQL Managed Instance can query linked servers **only on SQL Server and SQL MI**.
There is no native PostgreSQL (or other heterogeneous) linked server on MI; this is
**not supported today**. If your application depends on one, you have two options:

1. **Rearchitect** to remove the linked-server dependency. This is the long-term
   recommendation. Options include moving the data with ADF, Fabric, or CDC; reading
   from the app tier; or consolidating onto one engine.
2. **Use the workaround documented by the Data SQL Ninja team**: a SQL Server VM acting
   as a "gateway" between MI and PostgreSQL. This repo builds and tests that workaround.

## Results (tested 10–11 November 2026)

> **Note:** this is a small test on small VMs: SQL MI General Purpose 4 vCores, a
> `Standard_E2s_v5` gateway VM, PostgreSQL Flexible Server Burstable B1ms, and 5,000
> sample rows. The results show that the pattern works; they are not a performance
> benchmark. Test with your own sizing, data volumes and workload.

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
| Join on MI (pulls all 5,000 orders over both hops) | 134 | 136 | 133 |
| Pushdown view (join + aggregate in PostgreSQL, 5 rows return) | 17 | 17 | 18 |
| Single-row lookup via nested `OPENQUERY` | 15 | 14 | 14 |

Pushing work down to PostgreSQL was about 8x faster than joining on MI in this test
(5,000 rows). Measure with your own data volumes.

### Extended results (15 November 2026)

Full reports: [`evidence/extended-test.md`](evidence/extended-test.md) and
[`evidence/write-test.md`](evidence/write-test.md). Same small lab sizing as above.

**The cost of joining on MI grows with data volume; pushdown stays fast.** Here is the same
per-customer aggregate in both forms (median ms, totals identical in every case):

| Rows in PostgreSQL | Join/aggregate on MI | Pushdown view | Pushdown faster by |
|---:|---:|---:|---:|
| 5,000 | 148 | 21 | 7x |
| 50,000 | 1,269 | 33 | 39x |
| 500,000 | 12,509 | 224 | 56x |

**What the two hops add, compared with querying PostgreSQL directly** (median ms, timed
from the gateway VM):

| Query | Direct to PostgreSQL | Gateway → PostgreSQL (1 hop) | MI → gateway → PostgreSQL (2 hops) |
|---|---:|---:|---:|
| Single-row lookup | 1 | 2 | 14 |
| Aggregate, 5 rows back | 2 | 5 | 16 |
| All 5,000 orders | 26 | 128 | 137 |

For small results the two hops add about 13–14 ms. For large results most of the added
time comes from the gateway's ODBC linked server (hop 2), not from the MI hop.

**Other findings:**

- **Filters are not always pushed all the way to PostgreSQL.** With a four-part name on MI,
  the `WHERE` clause reaches the gateway, but the gateway's view still reads every row
  from PostgreSQL (all 5,000 rows for a 10-row result). Nested `OPENQUERY` sends the
  filter to PostgreSQL itself, so only 10 rows move.
- **Writes only work as pass-through.** `EXEC ('...') AT PG_LAB` nested in
  `EXEC (...) AT PGGATEWAY` can INSERT, UPDATE and DELETE. It needs `rpc out` on
  `PGGATEWAY` and write permission for the gateway login. INSERT, UPDATE and DELETE
  through four-part names or an `OPENQUERY` target fail.
- **There are no transactions across the hops.** A pass-through write inside
  `BEGIN TRAN` or `BEGIN DISTRIBUTED TRANSACTION` on MI fails with an MS DTC import error.
  Each pass-through write commits on its own and cannot be rolled back from MI.
- **Table-valued functions on the gateway work only through `OPENQUERY`.** A four-part
  call fails with "Remote table-valued function calls are not allowed."
- **On MI, define the linked server with MSOLEDBSQL or the "SQL Server" server type.**
  Both work. SQLNCLI is rejected as no longer supported.
- **`rpc out` on `PGGATEWAY` is needed only for `EXEC ... AT`.** Reads through synonyms,
  views and nested `OPENQUERY` work with it off, which is the default this repo keeps.

## Architecture

Full detail, including network design, the step-by-step query flow, security and identity,
sizing, and the mapping to the Ninja team article, is in
**[docs/architecture.md](docs/architecture.md)**.

```mermaid
flowchart LR
    App["Application"] --> MI
    subgraph VNET["One VNet 10.70.0.0/16"]
        MI["<b>Azure SQL Managed Instance</b><br/>mi-subnet 10.70.0.0/24<br/>synonyms dbo.pg_*<br/>linked server PGGATEWAY (MSOLEDBSQL)"]
        GW["<b>Gateway VM: SQL Server 2022</b><br/>gateway-subnet 10.70.1.10<br/>views PgGateway.pg.*<br/>linked server PG_LAB (MSDASQL)<br/>psqlODBC x64, System DSN PGLAB"]
        PG["<b>Azure Database for PostgreSQL</b><br/>Flexible Server, pg-subnet<br/>private access, database labdb"]
        BAS["Azure Bastion"]
        MI -- "Hop 1: TDS :1433<br/>SQL login mi_link" --> GW
        GW -- "Hop 2: TLS :5432<br/>login pgadmin" --> PG
        BAS -. "RDP" .-> GW
    end
```

**Why it works:** MI can only query linked servers on SQL Server, and you cannot install
drivers on it. A full SQL Server *can* host the PostgreSQL ODBC driver. So MI links to a
SQL Server VM, and that VM links to PostgreSQL through MSDASQL (the OLE DB Provider for
ODBC) and psqlODBC.

| Hop | From | To | Provider | Authentication | Encryption |
|---|---|---|---|---|---|
| 1 | SQL MI, linked server `PGGATEWAY` | Gateway SQL Server `10.70.1.10:1433` | `MSOLEDBSQL` | SQL login `mi_link` (`db_datareader` on `PgGateway` only) | `MSOLEDBSQL` defaults (encryption not forced) |
| 2 | Gateway, linked server `PG_LAB` | PostgreSQL `:5432` | `MSDASQL` → System DSN `PGLAB` → psqlODBC | PostgreSQL login `pgadmin` | TLS (`sslmode=require`) |

| Where | What you query | Resolves to |
|---|---|---|
| MI | `dbo.pg_orders` (synonym) | `PGGATEWAY.PgGateway.pg.orders` |
| Gateway | `pg.orders` (view) | `OPENQUERY(PG_LAB, 'SELECT ... FROM public.orders')` |
| PostgreSQL | `public.orders` | The real table |

## What it builds

- VNet with a delegated MI subnet (with an NSG and a route table), a gateway subnet
  (with a NAT gateway for the driver download), a delegated PostgreSQL subnet, and
  Azure Bastion
- Azure SQL Managed Instance, General Purpose Gen5 (`mi_vcores`, default 4), with
  32 GB of storage and LRS backups
- Azure Database for PostgreSQL Flexible Server (`pg_version`, B1ms), private
  access only, with a private DNS zone
- SQL Server 2022 VM (Standard by default, as in the article), registered with the SQL IaaS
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
| `resource_group_name` | rg-sqlmi-postgres-linked-server | Created by Terraform |
| `region` | centralus | Must have SQL MI quota |
| `name_prefix` | milab | 2–12 lowercase letters/digits; prefixes all resource names |
| `size` | Small | Gateway VM: Small / Medium / Large = E2s / E4s / E8s v5 |
| `vm_size_override` | (empty) | Exact gateway VM SKU, overrides `size` |
| `mi_vcores` | 4 | 4 / 8 / 16 / 24 / 32 |
| `pg_version` | 16 | 14 / 15 / 16 / 17 |
| `gateway_edition` | standard | standard (as in the article) / developer (lower-cost lab) |
| `admin_username` | labadmin | Gateway VM local administrator |
| `encryption_at_host` | false | Needs the `EncryptionAtHost` subscription feature |
| `bastion_sku` | Standard | Basic / Standard / Premium |
| `configure_in_guest` | true | false = infrastructure only |

## Deploy

Prerequisites:

- Terraform >= 1.5 and the Azure CLI, signed in (`az login`) to the target subscription.
- Permission to create resources and role assignments in the subscription (for example
  Owner, or Contributor plus User Access Administrator).
- SQL Managed Instance quota (vCores and subnet) in the target region. Check
  **Usage + quotas** in the portal before deploying.

> **Cost.** This lab runs SQL Managed Instance (General Purpose, billed hourly), a SQL Server
> 2022 **Standard** pay-as-you-go VM, Azure Bastion Standard, a NAT gateway and PostgreSQL
> Flexible Server. Set `gateway_edition = "developer"` for a lower-cost lab, and run
> `terraform destroy` when you are done.

Commands below are shown for bash; in PowerShell replace the trailing `\` line
continuation with a backtick (`` ` ``).

```bash
cd terraform
terraform init
terraform apply            # optional: -var 'region=westus2' -var 'pg_version=17'
```

Creation times in this test: Azure Bastion 28 minutes, SQL MI 9 minutes, PostgreSQL
6 minutes, gateway VM and SQL IaaS registration about 5 minutes, and the in-guest
linked server setup under 2 minutes. Many of these run in parallel. A new MI can take
considerably longer in some regions.

All lab credentials (VM local admin, gateway SQL admin, `mi_link`, PostgreSQL admin) share
one generated password: `terraform output -raw admin_password`.

## Verify

`terraform output next_steps` prints the exact command. It runs
[`scripts/Collect-Evidence.ps1`](scripts/Collect-Evidence.ps1) on the gateway VM, which
connects to MI and executes every check there:

```bash
az vm run-command invoke -g <rg> -n <gateway-vm> --command-id RunPowerShellScript \
  --scripts @scripts/Collect-Evidence.ps1 \
  --parameters "MiHost=<mi fqdn>" "ClientId=<gateway identity client id>" "PgHost=<postgres fqdn>"
```

The full Markdown report is written to `C:\sqlmi-pg-demo\evidence.md` on the VM. Run
Command returns only the last 4 KB of output.

To explore interactively, connect to the gateway VM with Bastion and use
[`sql/demo_queries.sql`](sql/demo_queries.sql) on MI. It covers four-part names, synonyms,
pushdown vs. local joins, nested `OPENQUERY`, and the direct-link failure.

The MI is **Entra-only**, and its Entra admin is the gateway VM's managed identity. To
query it as yourself:

1. Grant the MI's system identity the **Directory Readers** role in Microsoft Entra ID
   (required for `FROM EXTERNAL PROVIDER` logins).
2. Create a login for your user or group by running this on MI as the managed identity,
   for example with a Run Command on the gateway VM that connects the same way
   `scripts/Collect-Evidence.ps1` does:

   ```sql
   CREATE LOGIN [you@contoso.com] FROM EXTERNAL PROVIDER;
   ALTER SERVER ROLE sysadmin ADD MEMBER [you@contoso.com];  -- lab only
   ```

3. From the gateway VM (over Bastion), connect to MI's FQDN in SSMS with
   **Microsoft Entra MFA** authentication.

Alternatively, change the MI's Entra admin to your own group in the portal. Terraform
ignores changes to that setting.

### Optional: run the extended tests yourself

Two more scripts exercise behavior beyond the core checks. Run them on the gateway VM the
same way; each writes a Markdown report to `C:\sqlmi-pg-demo\` and removes its temporary
objects at the end.

| Script | What it tests |
|---|---|
| [`scripts/Test-Extended.ps1`](scripts/Test-Extended.ps1) | MI linked server provider variants, `rpc out`, table-valued functions, where a `WHERE` filter runs, join vs. pushdown at 5k / 50k / 500k rows, cost of each hop against a direct-to-PostgreSQL baseline |
| [`scripts/Test-Writes.ps1`](scripts/Test-Writes.ps1) | INSERT / UPDATE / DELETE and transactions from MI through both hops |

Both need the gateway SQL admin password. Pass it as a **protected** parameter so it is not
logged or stored in the Run Command definition:

```bash
az vm run-command create -g <rg> --vm-name <gateway-vm> --name ext-test   --script @scripts/Test-Extended.ps1   --parameters MiHost=<mi fqdn> ClientId=<gateway identity client id>   --protected-parameters PasswordB64=$(terraform -chdir=terraform output -raw admin_password | base64 -w0)
az vm run-command delete -g <rg> --vm-name <gateway-vm> --name ext-test --yes
```

## Considerations

- **Tested on small VMs only.** The results come from SQL MI General Purpose 4 vCores, a
  `Standard_E2s_v5` gateway VM, PostgreSQL Flexible Server Burstable B1ms, and 5,000
  sample rows (scaled to 500,000 for the data volume test). They show that the pattern
  works and how its costs compare; they do not predict performance at production sizing
  or data volumes. Test with your own sizing and workload.
- **Two hops add latency.** Large result sets suffer most. Against a direct-to-PostgreSQL
  baseline, the hops added about 13–14 ms to small queries. A join written on MI took
  12.5 seconds at 500,000 rows, against 224 ms for the same work pushed down to
  PostgreSQL. Push joins, aggregates and filters down to PostgreSQL with views or nested
  `OPENQUERY` on the gateway.
- **The gateway is a new single point of failure** that you have to patch, license
  (Standard), monitor, and make highly available. Plan for it.
- **Authentication.** The MI is **Entra-only** (no SQL logins). Its Entra admin is a
  managed identity on the gateway VM, which the setup scripts use. Entra-only on MI
  does not affect the linked servers: each hop authenticates with a SQL login that
  is defined on the *target* (the gateway SQL Server, then PostgreSQL). The article
  tested SQL auth only; Entra auth for the hops themselves was not tested here.
- **Treat it as read-oriented.** Writes work only as nested pass-through `EXEC ... AT`
  with `rpc out` enabled. They commit one at a time, and no transaction on MI, local or
  distributed, can span the hops.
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
| `docs/architecture.md` | Detailed architecture, query flow, security, and mapping to the Ninja team article |
| `evidence/` | Results captured from a real deployment |
| `scripts/Collect-Evidence.ps1` | Core checks on MI: the gap, both hops, synonyms, pushdown, latency |
| `scripts/Test-Extended.ps1` | Optional, run yourself: linked server variants, `rpc out`, table-valued functions, `WHERE` behavior, data volume, hop cost |
| `scripts/Test-Writes.ps1` | Optional, run yourself: writes and transactions from MI through both hops |

## References

- Data SQL Ninja Engineering team: [Using heterogeneous linked servers from Azure SQL MI](https://techcommunity.microsoft.com/blog/modernizationbestpracticesblog/using-heterogeneous-linked-servers-from-azure-sql-mi/3074530), the source of this design
- [Linked servers in Azure SQL Managed Instance](https://learn.microsoft.com/azure/azure-sql/managed-instance/transact-sql-tsql-differences-sql-server#linked-servers)
- [Create linked servers (SQL Server)](https://learn.microsoft.com/sql/relational-databases/linked-servers/create-linked-servers-sql-server-database-engine)
- [psqlODBC, the PostgreSQL ODBC driver](https://odbc.postgresql.org/)
- [Azure Database for PostgreSQL flexible server: private access (VNet integration)](https://learn.microsoft.com/azure/postgresql/flexible-server/concepts-networking-private)
