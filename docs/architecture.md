# Architecture

This document describes in detail how the solution in this repo is built and how a
query travels from Azure SQL Managed Instance to PostgreSQL. The design implements the
workaround published by the Microsoft **Data SQL Ninja Engineering team** in
[Using heterogeneous linked servers from Azure SQL MI](https://techcommunity.microsoft.com/blog/modernizationbestpracticesblog/using-heterogeneous-linked-servers-from-azure-sql-mi/3074530)
(Modernization Best Practices and Reusable Assets blog). The last section maps each step
of that article to the code here.

## 1. Why a gateway is needed

A linked server on SQL Server can use any OLE DB provider installed on the host, including
**MSDASQL**, the OLE DB Provider for ODBC, which can load any ODBC driver such as
psqlODBC for PostgreSQL. SQL Managed Instance is a managed service:

- You cannot install ODBC drivers or OLE DB providers on it.
- Linked server queries can only reach SQL Server family targets, through SQL Server's own
  OLE DB provider (`MSOLEDBSQL`).

This deployment showed that MI accepts the *definition* of a PostgreSQL linked server but
fails every query against it (see [`evidence/evidence-run.md`](../evidence/evidence-run.md),
section 3):

| Provider on MI | Query error |
|---|---|
| `MSDASQL` with a DSN or a driver connection string | `[Microsoft][ODBC Driver Manager] Data source name not found and no default driver specified` |
| `PGNP` (PostgreSQL OLE DB provider) | `The OLE DB provider "PGNP" has not been registered.` |

The workaround is to put a full **SQL Server** between MI and PostgreSQL. MI can link to
SQL Server natively, and that SQL Server can host the PostgreSQL ODBC driver.

## 2. Logical architecture

```mermaid
flowchart LR
    App["Application / user<br/>(T-SQL on MI)"]

    subgraph MI["Azure SQL Managed Instance"]
        SYN["LinkedServerDemo database<br/>synonyms dbo.pg_customers<br/>dbo.pg_orders<br/>dbo.pg_customer_order_totals"]
        LS1["Linked server PGGATEWAY<br/>provider MSOLEDBSQL<br/>login mapping → mi_link"]
        SYN --> LS1
    end

    subgraph GW["Gateway VM: SQL Server 2022 on Windows Server 2022"]
        DB["PgGateway database<br/>views pg.customers, pg.orders,<br/>pg.customer_order_totals<br/>(each = OPENQUERY over PG_LAB)"]
        LS2["Linked server PG_LAB<br/>provider MSDASQL<br/>login mapping → pgadmin"]
        DSN["64-bit System DSN PGLAB<br/>psqlODBC 'PostgreSQL Unicode(x64)'<br/>sslmode=require"]
        DB --> LS2 --> DSN
    end

    subgraph PG["Azure Database for PostgreSQL Flexible Server"]
        T["database labdb<br/>public.customers (5 rows)<br/>public.orders (5,000 rows)"]
    end

    App --> SYN
    LS1 -- "Hop 1: TDS, TCP 1433<br/>SQL login mi_link" --> DB
    DSN -- "Hop 2: PostgreSQL wire protocol over TLS, TCP 5432<br/>login pgadmin" --> T
```

| Layer | Object | Purpose |
|---|---|---|
| MI | Synonyms `dbo.pg_*` in `LinkedServerDemo` | Give applications local-looking names. Retargeting later (for example after a rearchitecture) is a synonym change, not an application change. |
| MI | Linked server `PGGATEWAY` | Points at the gateway's local address, `10.70.1.10`. Provider `MSOLEDBSQL`, no provider string, default server options (`rpc out` off), as the article recommends. |
| Gateway | Database `PgGateway`, schema `pg` | One view per PostgreSQL object you expose. MI reaches them with four-part names (`PGGATEWAY.PgGateway.pg.<view>`), as the article describes. |
| Gateway | View `pg.customer_order_totals` | A pushdown view: the join and aggregate run inside PostgreSQL, so only the result rows cross the two hops. |
| Gateway | Linked server `PG_LAB` | Provider `MSDASQL` over the System DSN `PGLAB`. `rpc out` is enabled only because the setup seeds the sample data with `EXEC (...) AT PG_LAB`; reads do not need it. MSDASQL runs in-process (`AllowInProcess = 1`). |
| Gateway | System DSN `PGLAB` (64-bit) | psqlODBC driver; server, port 5432, database `labdb`, `sslmode=require`. No password is stored in the DSN; the linked server login mapping supplies it. |
| PostgreSQL | Database `labdb` | Sample `customers` and `orders` tables, created and loaded *through* `PG_LAB` with `EXEC ... AT`. That proves the gateway can also run pass-through statements. |

## 3. Network architecture

All components live in **one virtual network**. The article places the gateway VM in a
subnet of MI's virtual network, which is what this repo does. The *source* database can be
elsewhere: on-premises over ExpressRoute, or in another Azure VNet over peering.

```mermaid
flowchart TB
    subgraph VNET["VNet 10.70.0.0/16"]
        direction TB
        subgraph S1["mi-subnet 10.70.0.0/24"]
            MI["<b>SQL Managed Instance</b><br/>VNet-local endpoint :1433<br/>delegated to Microsoft.Sql/managedInstances<br/>NSG milab-mi-nsg + route table milab-mi-rt"]
        end
        subgraph S2["gateway-subnet 10.70.1.0/24"]
            VM["<b>Gateway VM milab-gw</b><br/>10.70.1.10 (static), no public IP<br/>NSG milab-gw-nsg: 1433 allowed from mi-subnet<br/>NAT gateway for outbound"]
        end
        subgraph S3["pg-subnet 10.70.2.0/24"]
            PG["<b>PostgreSQL Flexible Server</b><br/>private access only, :5432<br/>delegated to Microsoft.DBforPostgreSQL/flexibleServers"]
        end
        subgraph S4["AzureBastionSubnet 10.70.3.0/26"]
            BAS["<b>Azure Bastion</b> (Standard)"]
        end
    end
    DNS[("Private DNS zone<br/>*.private.postgres.database.azure.com<br/>linked to the VNet")]
    NAT["NAT gateway + public IP<br/>(outbound only)"]
    Internet(("Internet"))

    MI -- "TCP 1433" --> VM
    VM -- "TCP 5432" --> PG
    VM -. "resolves PostgreSQL FQDN" .-> DNS
    BAS -- "RDP 3389" --> VM
    VM -- "psqlODBC download (HTTPS)" --> NAT --> Internet
```

| Subnet | CIDR | Contents | Controls |
|---|---|---|---|
| `mi-subnet` | 10.70.0.0/24 | SQL MI | Delegated to `Microsoft.Sql/managedInstances`. NSG and route table must be attached *before* MI is created; Azure then injects the rules and routes MI needs through a network intent policy. Terraform ignores those injected rules and routes so it never fights them. |
| `gateway-subnet` | 10.70.1.0/24 | Gateway VM (`10.70.1.10`) | NSG explicitly allows **TCP 1433 from `10.70.0.0/24` (MI)** and RDP 3389 from inside the VNet (Bastion). Azure's default `AllowVnetInBound` rule still admits other VNet traffic, so add a deny rule for 1433 from `VirtualNetwork` if you need MI-only access. A NAT gateway provides outbound internet access only, for the psqlODBC download. Nothing inbound from the internet. |
| `pg-subnet` | 10.70.2.0/24 | PostgreSQL Flexible Server | Delegated to `Microsoft.DBforPostgreSQL/flexibleServers`. Public network access is disabled. Name resolution through a private DNS zone linked to the VNet. |
| `AzureBastionSubnet` | 10.70.3.0/26 | Azure Bastion | The only interactive path to the VM. |

Name resolution:

- **MI**: the gateway reaches MI on its VNet-local FQDN,
  `<mi-name>.<dns-zone>.database.windows.net`, which resolves to MI's private IP in
  `mi-subnet`. MI's public endpoint is not enabled.
- **PostgreSQL**: the FQDN `<server>.postgres.database.azure.com` resolves through the
  VNet-linked private DNS zone to its private IP (`10.70.2.4` in the test run).
- **Gateway**: MI's linked server uses the gateway's static private IP directly.

## 4. Query flow, step by step

What happens when an application on MI runs `SELECT ... FROM dbo.pg_customer_order_totals`:

```mermaid
sequenceDiagram
    autonumber
    participant App as Application
    participant MI as SQL MI
    participant GW as Gateway SQL Server
    participant ODBC as MSDASQL + psqlODBC
    participant PG as PostgreSQL

    App->>MI: SELECT * FROM dbo.pg_customer_order_totals
    MI->>MI: Synonym resolves to PGGATEWAY.PgGateway.pg.customer_order_totals
    MI->>GW: TDS to 10.70.1.10:1433, login mi_link (MSOLEDBSQL)
    GW->>GW: View pg.customer_order_totals = OPENQUERY(PG_LAB, '...')
    GW->>ODBC: MSDASQL in-process opens DSN PGLAB
    ODBC->>PG: TLS to :5432, login pgadmin, sends the query text as-is
    PG->>PG: Join + GROUP BY executed inside PostgreSQL
    PG-->>ODBC: 5 rows
    ODBC-->>GW: OLE DB rowset
    GW-->>MI: 5 rows over TDS
    MI-->>App: 5 rows
```

How much work crosses the hops depends on where the query logic lives:

| Pattern | What crosses both hops | Measured latency (warm) |
|---|---|---|
| Join written on MI over `dbo.pg_customers` + `dbo.pg_orders` | All 5,000 order rows, then joined on MI | ~133–136 ms |
| Pushdown view `pg.customer_order_totals` | 5 aggregated rows | ~17–18 ms |
| Nested `OPENQUERY(PGGATEWAY, 'SELECT * FROM OPENQUERY(PG_LAB, ''...'')')` | Only the rows the inner PostgreSQL query returns | ~14–15 ms for one row |

## 5. Security and identity

| Connection | Authentication | Notes |
|---|---|---|
| Client → MI | **Microsoft Entra only** | MI is deployed Entra-only, the recommended posture and one often enforced by policy. Its Entra admin is the gateway VM's user-assigned managed identity, `milab-gw-id`, which the setup scripts use. |
| MI → gateway (hop 1) | SQL login `mi_link` on the gateway | `mi_link` is `db_datareader` on `PgGateway` only. Provider defaults (no provider string), so encryption is not forced on this hop. To require it, install a CA-issued certificate on the gateway and set `Force Encryption`. |
| Gateway → PostgreSQL (hop 2) | PostgreSQL login `pgadmin` | Set in the linked server login mapping, not in the DSN. The DSN uses `sslmode=require`. |
| Operator → gateway VM | Local admin over RDP | Through Azure Bastion; no public IP on the VM. |

Entra-only authentication on MI does not affect the linked servers: each hop authenticates
with a SQL credential defined on its **target**, a SQL login on the gateway, then a
PostgreSQL login. This matches the article, which tested standard SQL authentication only.
Both linked servers map all local logins (`@locallogin = NULL`) to that single remote login.

## 6. Components and sizing used in the test

| Component | Configuration in this repo | Notes |
|---|---|---|
| SQL Managed Instance | General Purpose, Gen5, 4 vCores, 32 GB, LRS backup, Entra-only | `mi_vcores` parameter: 4 / 8 / 16 / 24 / 32 |
| Gateway VM | SQL Server 2022 **Standard** on Windows Server 2022, `Standard_E2s_v5`, Premium SSD | Standard edition by default, as in the article (`gateway_edition = "developer"` is available for a lower-cost lab). Registered with the SQL IaaS Agent extension, which enables TCP 1433 and mixed-mode authentication. |
| ODBC driver | psqlODBC 18.00.0006 x64 | Pinned in `scripts/gateway_setup.ps1` |
| PostgreSQL | Flexible Server, Burstable B1ms, 32 GB, version 16 | `pg_version` parameter: 14 / 15 / 16 / 17 |
| Access | Azure Bastion Standard | Native-client tunnelling enabled |

## 7. Deployment automation

```mermaid
flowchart LR
    TF["terraform apply"] --> NET["VNet, subnets, NSGs,<br/>route table, NAT, Bastion"]
    NET --> MI["SQL MI<br/>(Entra-only)"]
    NET --> PG["PostgreSQL + private DNS"]
    NET --> VM["Gateway VM + managed identity<br/>+ SQL IaaS registration"]
    PG --> RC1["Run Command 1<br/>gateway_setup.ps1"]
    VM --> RC1
    RC1 --> RC2["Run Command 2<br/>mi_link.ps1"]
    MI --> RC2
```

1. **Terraform** creates the infrastructure. VNet, Bastion and the VM use Azure Verified
   Modules; MI and PostgreSQL use native `azurerm` resources.
2. **Run Command `gateway-setup`** ([`scripts/gateway_setup.ps1`](../scripts/gateway_setup.ps1))
   runs on the VM. It installs psqlODBC, creates the DSN, checks TCP 5432 and creates
   `PG_LAB`. It then seeds PostgreSQL with `EXEC ... AT`, creates `PgGateway` and its
   views, creates `mi_link`, and runs a smoke test.
3. **Run Command `mi-link`** ([`scripts/mi_link.ps1`](../scripts/mi_link.ps1)) also runs on
   the VM, because it is the only machine inside the VNet that can reach MI. It signs in to
   MI with the VM's managed identity, creates `PGGATEWAY`, the `LinkedServerDemo` database
   and its synonyms, and runs a smoke test through both hops.

Both scripts can be run again safely. Re-running drops and recreates the linked servers
and leaves data intact.

## 8. Mapping to the Ninja team article

| Step in the article | Where it is implemented |
|---|---|
| Deploy a SQL Server VM in a subnet of MI's VNet (Standard edition) | `module "gateway"` in [`terraform/main.tf`](../terraform/main.tf), `gateway-subnet` |
| Open the required ports and check the VM's SQL firewall rule (PostgreSQL 5432) | Gateway NSG (1433 from MI), SQL IaaS registration (Windows firewall and TCP), PostgreSQL in a VNet-integrated subnet |
| Install the 64-bit PostgreSQL ODBC driver and verify connectivity | `gateway_setup.ps1` step 1, plus the `Test-NetConnection` check on 5432 |
| Create a System DSN in the 64-bit ODBC administrator | `gateway_setup.ps1` step 2 (`Add-OdbcDsn -DsnType System -Platform 64-bit`) |
| Create a linked server on the VM with the Microsoft OLE DB Provider for ODBC, with credentials on the Security tab | `gateway_setup.ps1` step 3 (`sp_addlinkedserver ... MSDASQL`, `sp_addlinkedsrvlogin`) |
| Create a schema and views on the VM for each object to expose | `gateway_setup.ps1` step 5 (`PgGateway.pg.*`) |
| Create a linked server on MI pointing at the VM's local address, with SQL credentials | `mi_link.ps1` step 1 (`PGGATEWAY` → `10.70.1.10`, login `mi_link`) |
| Leave server options at default unless RPC is needed | MI's `PGGATEWAY` keeps the defaults. `rpc out` is enabled only on the gateway's `PG_LAB`, because setup seeds the sample data with `EXEC ... AT`. |
| Query with four-part names; use synonyms to simplify access | `mi_link.ps1` step 2 (`dbo.pg_*` synonyms); [`sql/demo_queries.sql`](../sql/demo_queries.sql) |
| Improve join performance with a view or table-valued function on the VM and `OPENQUERY` pushdown, or nested `OPENQUERY` | `pg.customer_order_totals` view; nested `OPENQUERY` in the demo and evidence |
