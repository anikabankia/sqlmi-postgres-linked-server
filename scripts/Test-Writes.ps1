<#
  Optional test you can run yourself. From the repo root (bash; the password is passed as
  a protected parameter so it is not logged or kept in the Run Command definition):

    az vm run-command create -g <rg> --vm-name <gateway-vm> --name write-test       --script @scripts/Test-Writes.ps1       --parameters MiHost=<mi fqdn> ClientId=<gateway identity client id>       --protected-parameters PasswordB64=$(terraform -chdir=terraform output -raw admin_password | base64 -w0)
    az vm run-command delete -g <rg> --vm-name <gateway-vm> --name write-test --yes

  Write test through SQL MI -> gateway SQL Server -> PostgreSQL.
  Runs ON THE GATEWAY VM. Writes a Markdown report to C:\sqlmi-pg-demo\write-test.md.
  Uses a scratch table public.write_test in PostgreSQL and view PgGateway.pg.write_test
  on the gateway; both are removed at the end, any temporary grant is revoked, and
  rpc out on PGGATEWAY is set back to its default (off).
#>
param(
  [Parameter(Mandatory)][string]$MiHost,
  [Parameter(Mandatory)][string]$ClientId,
  [Parameter(Mandatory)][string]$PasswordB64,
  [string]$SqlAdmin = 'sqladmin',
  [string]$LinkedServer = 'PGGATEWAY',          # MI -> gateway linked server
  [string]$GatewayLinkedServer = 'PG_LAB',      # gateway -> PostgreSQL linked server
  [string]$LinkLogin = 'mi_link',               # gateway SQL login used by MI
  [string]$GatewayDatabase = 'PgGateway',
  [string]$DemoDatabase = 'LinkedServerDemo',
  [string]$OutFile = 'C:\sqlmi-pg-demo\write-test.md'
)
$ErrorActionPreference = 'Stop'
$Password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PasswordB64))

# Gateway (local SQL Server) as the SQL admin, for setup/cleanup only
$gw = New-Object System.Data.SqlClient.SqlConnection "Server=localhost;Database=$GatewayDatabase;User ID=$SqlAdmin;Password=$Password;Encrypt=true;TrustServerCertificate=true"
$gw.Open()
# MI as its Entra admin (the VM's managed identity); every TEST runs here
$tok = (Invoke-RestMethod -Uri "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fdatabase.windows.net%2F&client_id=$ClientId" -Headers @{ Metadata = 'true' } -UseBasicParsing).access_token
$mi = New-Object System.Data.SqlClient.SqlConnection "Server=tcp:$MiHost,1433;Database=$DemoDatabase;Encrypt=true;Connect Timeout=30"
$mi.AccessToken = $tok
$mi.Open()

function Exec($cn, [string]$sql) {
  $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 120
  return $c.ExecuteNonQuery()
}
function Rows([string]$sql) {
  $c = $mi.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 120
  $dt = New-Object System.Data.DataTable; $dt.Load($c.ExecuteReader())
  return (($dt.Rows | ForEach-Object { "($($_.id), $($_.note))" }) -join ' ')
}
function ErrMsg($e) {
  $m = $e.Exception.InnerException.Message; if (-not $m) { $m = $e.Exception.Message }
  return ($m -replace '[\r\n]+', ' ' -replace '\|', '/')
}
# Current contents of the PostgreSQL table, read FROM MI through both hops
$readBack = "SELECT * FROM OPENQUERY($LinkedServer, 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''SELECT id, note FROM public.write_test ORDER BY id'')')"

$report = New-Object System.Collections.Generic.List[string]
function Test-Step([string]$name, [string]$sql) {
  try {
    $n = Exec $mi $sql
    $res = "Succeeded (rows affected: $n)"
  } catch { $res = "Fails: " + (ErrMsg $_) }
  try { $after = Rows $readBack } catch { $after = 'read-back failed: ' + (ErrMsg $_) }
  if (-not $after) { $after = '(empty)' }
  $sqlCell = ($sql -replace '\|', '/' -replace '[\r\n]+', ' ')
  $report.Add("| $name | ``$sqlCell`` | $res | $after |")
}
$header = '| Test | T-SQL executed on SQL MI | Result | public.write_test in PostgreSQL afterwards |'
$sep    = '|---|---|---|---|'

try {
# ---------------- Setup (on the gateway, as SQL admin) ----------------
Exec $gw "EXEC (N'DROP TABLE IF EXISTS public.write_test') AT [$GatewayLinkedServer];" | Out-Null
Exec $gw "EXEC (N'CREATE TABLE public.write_test (id int PRIMARY KEY, note varchar(50))') AT [$GatewayLinkedServer];" | Out-Null
Exec $gw "CREATE OR ALTER VIEW pg.write_test AS SELECT * FROM OPENQUERY([$GatewayLinkedServer], 'SELECT id, note FROM public.write_test');" | Out-Null

$report.Add("## Write test: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC")
$report.Add('')
$report.Add("Every test statement ran on **SQL MI** ``$MiHost``. The read-back column is queried from MI through both hops. Scratch table ``public.write_test`` in PostgreSQL is exposed on the gateway as view ``$GatewayDatabase.pg.write_test``.")
$report.Add('')

# ---------------- Phase 1: as deployed ($LinkLogin = db_datareader, rpc out off on MI) ----------------
Exec $mi "EXEC sp_serveroption N'$LinkedServer', N'rpc out', N'false';" | Out-Null
$report.Add("### Phase 1: lab as deployed (``$LinkLogin`` is ``db_datareader`` on ``$GatewayDatabase``; ``rpc out`` off on ``$LinkedServer``, the default)")
$report.Add(''); $report.Add($header); $report.Add($sep)
Test-Step '1.1 INSERT via four-part name (gateway view)' "INSERT INTO $LinkedServer.$GatewayDatabase.pg.write_test (id, note) VALUES (11, 'fourpart');"
Test-Step '1.2 Pass-through INSERT, nested EXEC ... AT' "EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (12, ''''passthrough'''')'') AT $GatewayLinkedServer') AT $LinkedServer;"
$report.Add('')

# ---------------- Phase 2: grant write permission + rpc out (temporary) ----------------
Exec $gw "ALTER ROLE db_datawriter ADD MEMBER [$LinkLogin];" | Out-Null
Exec $mi "EXEC sp_serveroption N'$LinkedServer', N'rpc out', N'true';" | Out-Null
$report.Add("### Phase 2: temporarily ``$LinkLogin`` in ``db_datawriter`` on ``$GatewayDatabase``, and ``rpc out`` on for ``$LinkedServer``")
$report.Add(''); $report.Add($header); $report.Add($sep)
Test-Step '2.1 INSERT via four-part name (gateway view)' "INSERT INTO $LinkedServer.$GatewayDatabase.pg.write_test (id, note) VALUES (21, 'fourpart');"
Test-Step '2.2 INSERT via OPENQUERY target' "INSERT INTO OPENQUERY($LinkedServer, 'SELECT id, note FROM $GatewayDatabase.pg.write_test') (id, note) VALUES (22, 'openquery');"
Test-Step '2.3 Pass-through INSERT, nested EXEC ... AT' "EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (23, ''''passthrough'''')'') AT $GatewayLinkedServer') AT $LinkedServer;"
Test-Step '2.4 Pass-through UPDATE, nested EXEC ... AT' "EXEC (N'EXEC (N''UPDATE public.write_test SET note = ''''updated'''' WHERE id = 23'') AT $GatewayLinkedServer') AT $LinkedServer;"
Test-Step '2.5 UPDATE via four-part name (gateway view)' "UPDATE $LinkedServer.$GatewayDatabase.pg.write_test SET note = 'fp-updated' WHERE id = 23;"
Test-Step '2.6 DELETE via four-part name (gateway view)' "DELETE FROM $LinkedServer.$GatewayDatabase.pg.write_test WHERE id = 23;"
Test-Step '2.7 Pass-through DELETE, nested EXEC ... AT' "EXEC (N'EXEC (N''DELETE FROM public.write_test WHERE id = 23'') AT $GatewayLinkedServer') AT $LinkedServer;"
$report.Add('')

# ---------------- Phase 3: transactions ----------------
$report.Add('### Phase 3: transactions spanning the hops (`db_datawriter` and `rpc out` still on)')
$report.Add(''); $report.Add($header); $report.Add($sep)
Test-Step '3.1 BEGIN DISTRIBUTED TRANSACTION + pass-through INSERT' "SET XACT_ABORT ON; BEGIN DISTRIBUTED TRANSACTION; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (31, ''''dtc'''')'') AT $GatewayLinkedServer') AT $LinkedServer; COMMIT;"
Test-Step '3.2 Local BEGIN TRAN + pass-through INSERT, then COMMIT' "SET XACT_ABORT ON; BEGIN TRAN; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (32, ''''localtran'''')'') AT $GatewayLinkedServer') AT $LinkedServer; COMMIT;"
Test-Step '3.3 Local BEGIN TRAN + pass-through INSERT, then ROLLBACK' "SET XACT_ABORT ON; BEGIN TRAN; EXEC (N'EXEC (N''INSERT INTO public.write_test (id, note) VALUES (33, ''''rolledback'''')'') AT $GatewayLinkedServer') AT $LinkedServer; ROLLBACK;"
# make sure no transaction is left open on the MI connection
try { Exec $mi "IF @@TRANCOUNT > 0 ROLLBACK;" | Out-Null } catch {}
$report.Add('')

} catch {
  $report.Add("**Test run aborted:** $(ErrMsg $_)"); $report.Add('')
} finally {
# ---------------- Cleanup (always runs) ----------------
try { Exec $mi "IF @@TRANCOUNT > 0 ROLLBACK;" | Out-Null } catch {}
$clean = @()
foreach ($s in @(
    "ALTER ROLE db_datawriter DROP MEMBER [$LinkLogin];",
    "DROP VIEW IF EXISTS pg.write_test;",
    "EXEC (N'DROP TABLE IF EXISTS public.write_test') AT [$GatewayLinkedServer];")) {
  try { Exec $gw $s | Out-Null; $clean += "OK: $s" } catch { $clean += "FAILED: $s : $(ErrMsg $_)" }
}
try { Exec $mi "EXEC sp_serveroption N'$LinkedServer', N'rpc out', N'false';" | Out-Null; $clean += "OK: rpc out on $LinkedServer set back to false (default)" } catch { $clean += "FAILED: reset rpc out: $(ErrMsg $_)" }
try { $isWriter = (New-Object System.Data.SqlClient.SqlCommand("SELECT IS_ROLEMEMBER('db_datawriter','$LinkLogin')", $gw)).ExecuteScalar() } catch { $isWriter = 'unknown' }
$report.Add('### Cleanup')
$report.Add('')
$clean | ForEach-Object { $report.Add("- $_") }
$report.Add("- ``$LinkLogin`` member of ``db_datawriter`` after cleanup: $isWriter (0 = no)")
$report.Add('')
$gw.Close(); $mi.Close()

New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null
$report | Out-File -FilePath $OutFile -Encoding utf8
}
$report
