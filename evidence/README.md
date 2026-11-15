# Evidence

Captured from a real deployment of this repo on 10–11 November 2026 (Azure, centralus;
SQL MI General Purpose Gen5 4 vCores, Entra-only; PostgreSQL Flexible Server 16;
SQL Server 2022 Standard gateway VM). Every test statement was executed on SQL MI unless
the report says otherwise. Host names are replaced with placeholders.

| File | Produced by | What it shows |
|---|---|---|
| [`setup-output.txt`](setup-output.txt) | The two Run Commands in `terraform/in_guest.tf` | Each hop being configured, with smoke tests |
| [`evidence-run.md`](evidence-run.md) | [`scripts/Collect-Evidence.ps1`](../scripts/Collect-Evidence.ps1) | Instance identity, linked servers, the failed direct PostgreSQL link, PostgreSQL version read through both hops, four-part names, synonyms, pushdown, latency |
| [`extended-test.md`](extended-test.md) | [`scripts/Test-Extended.ps1`](../scripts/Test-Extended.ps1), 15 November 2026 | MI linked server provider variants, `rpc out`, table-valued functions, where a `WHERE` filter runs, data volume (5k / 50k / 500k rows), cost of each hop against a direct-to-PostgreSQL baseline |
| [`write-test.md`](write-test.md) | [`scripts/Test-Writes.ps1`](../scripts/Test-Writes.ps1), 15 November 2026 | INSERT / UPDATE / DELETE and transactions from MI through both hops |

All tests ran on the small lab sizing above. Treat the timings as relative, not as a
performance benchmark.

To reproduce, deploy from [`terraform/`](../terraform) and run the command printed by
`terraform output next_steps`. Run the extended and write tests as described in the main
[README](../README.md#optional-run-the-extended-tests-yourself).
