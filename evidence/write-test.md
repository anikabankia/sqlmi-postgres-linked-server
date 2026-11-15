## Write test: 2026-11-15 20:00 UTC

Every test statement ran on **SQL MI** `<mi-name>.<dns-zone>.database.windows.net`. The read-back column is queried from MI through both hops. Scratch table `public.write_test` in PostgreSQL is exposed on the gateway as view `PgGateway.pg.write_test`.

### Phase 1: lab as deployed (`mi_link` is `db_datareader` on `PgGateway`; `rpc out` off on `PGGATEWAY`, the default)

| Test | T-SQL executed on SQL MI | Result | public.write_test in PostgreSQL afterwards |
|---|---|---|---|
| 1.1 INSERT via four-part name (gateway view) | `INSERT INTO PGGATEWAY.PgGateway.pg.write_test (id, note) VALUES (11, 'fourpart');` | Fails: Could not create an acceptable cursor. OLE DB provider "MSOLEDBSQL" for linked server "PGGATEWAY" returned message "Multiple-step OLE DB operation generated errors. Check each OLE DB status value, if available. No work was done.". | (empty) |
| 1.2 Pass-through INSERT, nested EXEC ... AT | `EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (12, ''''passthrough'''')'') AT PG_LAB') AT PGGATEWAY;` | Fails: Server 'PGGATEWAY' is not configured for RPC. | (empty) |

### Phase 2: temporarily `mi_link` in `db_datawriter` on `PgGateway`, and `rpc out` on for `PGGATEWAY`

| Test | T-SQL executed on SQL MI | Result | public.write_test in PostgreSQL afterwards |
|---|---|---|---|
| 2.1 INSERT via four-part name (gateway view) | `INSERT INTO PGGATEWAY.PgGateway.pg.write_test (id, note) VALUES (21, 'fourpart');` | Fails: Could not create an acceptable cursor. OLE DB provider "MSOLEDBSQL" for linked server "PGGATEWAY" returned message "Multiple-step OLE DB operation generated errors. Check each OLE DB status value, if available. No work was done.". | (empty) |
| 2.2 INSERT via OPENQUERY target | `INSERT INTO OPENQUERY(PGGATEWAY, 'SELECT id, note FROM PgGateway.pg.write_test') (id, note) VALUES (22, 'openquery');` | Fails: Could not create an acceptable cursor. OLE DB provider "MSOLEDBSQL" for linked server "PGGATEWAY" returned message "Multiple-step OLE DB operation generated errors. Check each OLE DB status value, if available. No work was done.". | (empty) |
| 2.3 Pass-through INSERT, nested EXEC ... AT | `EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (23, ''''passthrough'''')'') AT PG_LAB') AT PGGATEWAY;` | Succeeded (rows affected: 1) | (23, passthrough) |
| 2.4 Pass-through UPDATE, nested EXEC ... AT | `EXEC (N'EXEC (N''UPDATE public.write_test SET note = ''''updated'''' WHERE id = 23'') AT PG_LAB') AT PGGATEWAY;` | Succeeded (rows affected: 1) | (23, updated) |
| 2.5 UPDATE via four-part name (gateway view) | `UPDATE PGGATEWAY.PgGateway.pg.write_test SET note = 'fp-updated' WHERE id = 23;` | Fails: The operation could not be performed because OLE DB provider "MSDASQL" for linked server "PG_LAB" was unable to begin a distributed transaction. OLE DB provider "MSDASQL" for linked server "PG_LAB" returned message "XARMcreate error code=8004d026:Please enable XA transaction in MSDTC security configuration". | (23, updated) |
| 2.6 DELETE via four-part name (gateway view) | `DELETE FROM PGGATEWAY.PgGateway.pg.write_test WHERE id = 23;` | Fails: The operation could not be performed because OLE DB provider "MSDASQL" for linked server "PG_LAB" was unable to begin a distributed transaction. OLE DB provider "MSDASQL" for linked server "PG_LAB" returned message "XARMcreate error code=8004d026:Please enable XA transaction in MSDTC security configuration". | (23, updated) |
| 2.7 Pass-through DELETE, nested EXEC ... AT | `EXEC (N'EXEC (N''DELETE FROM public.write_test WHERE id = 23'') AT PG_LAB') AT PGGATEWAY;` | Succeeded (rows affected: 1) | (empty) |

### Phase 3: transactions spanning the hops (`db_datawriter` and `rpc out` still on)

| Test | T-SQL executed on SQL MI | Result | public.write_test in PostgreSQL afterwards |
|---|---|---|---|
| 3.1 BEGIN DISTRIBUTED TRANSACTION + pass-through INSERT | `SET XACT_ABORT ON; BEGIN DISTRIBUTED TRANSACTION; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (31, ''''dtc'''')'') AT PG_LAB') AT PGGATEWAY; COMMIT;` | Fails: Import of Microsoft Distributed Transaction Coordinator (MS DTC) transaction failed: 0x80070057(The parameter is incorrect.). | (empty) |
| 3.2 Local BEGIN TRAN + pass-through INSERT, then COMMIT | `SET XACT_ABORT ON; BEGIN TRAN; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (32, ''''localtran'''')'') AT PG_LAB') AT PGGATEWAY; COMMIT;` | Fails: Import of Microsoft Distributed Transaction Coordinator (MS DTC) transaction failed: 0x80070057(The parameter is incorrect.). | (empty) |
| 3.3 Local BEGIN TRAN + pass-through INSERT, then ROLLBACK | `SET XACT_ABORT ON; BEGIN TRAN; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (33, ''''rolledback'''')'') AT PG_LAB') AT PGGATEWAY; ROLLBACK;` | Fails: Import of Microsoft Distributed Transaction Coordinator (MS DTC) transaction failed: 0x80070057(The parameter is incorrect.). | (empty) |

### Cleanup

- OK: ALTER ROLE db_datawriter DROP MEMBER [mi_link];
- OK: DROP VIEW IF EXISTS pg.write_test;
- OK: EXEC (N'DROP TABLE IF EXISTS public.write_test') AT [PG_LAB];
- OK: rpc out on PGGATEWAY set back to false (default)
- `mi_link` member of `db_datawriter` after cleanup: 0 (0 = no)

