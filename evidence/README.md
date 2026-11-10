# Evidence

Captured from a real deployment of this repo on 10 November 2026 (Azure, centralus;
SQL MI General Purpose Gen5 4 vCores, PostgreSQL Flexible Server 16, SQL Server 2022
gateway VM).

| File | What it shows |
|---|---|
| [`evidence-run.md`](evidence-run.md) | Output of [`scripts/Collect-Evidence.ps1`](../scripts/Collect-Evidence.ps1). Every query was executed **on SQL MI**: instance identity, linked servers, the failed direct PostgreSQL link, the PostgreSQL version read through both hops, four-part names, synonyms, the pushdown view and latency. |
| [`setup-output.txt`](setup-output.txt) | Output of the two Azure Run Commands that configured each hop (`scripts/gateway_setup.ps1` on the gateway, `scripts/mi_link.ps1` against MI), including their smoke tests. |

To reproduce, deploy from [`terraform/`](../terraform) and run the command printed by
`terraform output next_steps`.
