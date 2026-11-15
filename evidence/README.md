# Evidence

Captured from a real deployment of this repo on 10–11 November 2026 (Azure, centralus;
SQL MI General Purpose Gen5 4 vCores, Entra-only; PostgreSQL Flexible Server 16;
SQL Server 2022 Standard gateway VM). Every test statement was executed on SQL MI unless
the report says otherwise. Host names are replaced with placeholders.

| File | Produced by | What it shows |
|---|---|---|
| [`setup-output.txt`](setup-output.txt) | The two Run Commands in `terraform/in_guest.tf` | Each hop being configured, with smoke tests |
| [`evidence-run.md`](evidence-run.md) | [`scripts/Collect-Evidence.ps1`](../scripts/Collect-Evidence.ps1) | Instance identity, linked servers, the failed direct PostgreSQL link, PostgreSQL version read through both hops, four-part names, synonyms, pushdown, latency |

To reproduce, deploy from [`terraform/`](../terraform) and run the command printed by
`terraform output next_steps`. For further behavior (provider variants, `rpc out`,
table-valued functions, data volume, writes and transactions), run
[`scripts/Test-Extended.ps1`](../scripts/Test-Extended.ps1) and
[`scripts/Test-Writes.ps1`](../scripts/Test-Writes.ps1) in your own deployment, as described
in the main [README](../README.md#optional-run-the-extended-tests-yourself).
