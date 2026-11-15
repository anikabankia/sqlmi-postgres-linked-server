<#
  Optional test you can run yourself. From the repo root (bash; the password is passed as
  a protected parameter so it is not logged or kept in the Run Command definition):

    az vm run-command create -g <rg> --vm-name <gateway-vm> --name ext-test       --script @scripts/Test-Extended.ps1       --parameters MiHost=<mi fqdn> ClientId=<gateway identity client id>       --protected-parameters PasswordB64=$(terraform -chdir=terraform output -raw admin_password | base64 -w0)
    az vm run-command delete -g <rg> --vm-name <gateway-vm> --name ext-test --yes

  Extended validation of the SQL MI -> gateway -> PostgreSQL workaround.
  Runs ON THE GATEWAY VM. Report: C:\sqlmi-pg-demo\extended-test.md
  Temporary objects are removed at the end; rpc out on PGGATEWAY is left at the
  value given by -FinalMiRpcOut (default: false = article default).
#>
param(
  [Parameter(Mandatory)][string]$MiHost,
  [Parameter(Mandatory)][string]$ClientId,
  [Parameter(Mandatory)][string]$PasswordB64,
  [string]$SqlAdmin = 'sqladmin',
  [string]$GatewayIp = '10.70.1.10',
  [string]$FinalMiRpcOut = 'false',
  [string]$LinkedServer = 'PGGATEWAY',          # MI -> gateway linked server
  [string]$GatewayLinkedServer = 'PG_LAB',      # gateway -> PostgreSQL linked server
  [string]$LinkLogin = 'mi_link',               # gateway SQL login used by MI
  [string]$GatewayDatabase = 'PgGateway',
  [string]$DemoDatabase = 'LinkedServerDemo',
  [string]$DsnName = 'PGLAB',                   # gateway System DSN to PostgreSQL (baseline test)
  [string]$PgUser = 'pgadmin',                  # PostgreSQL login (same generated password)
  [string]$OutFile = 'C:\sqlmi-pg-demo\extended-test.md'
)
$ErrorActionPreference = 'Stop'
$Password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PasswordB64))

$gw = New-Object System.Data.SqlClient.SqlConnection "Server=localhost;Database=$GatewayDatabase;User ID=$SqlAdmin;Password=$Password;Encrypt=true;TrustServerCertificate=true"
$gw.Open()
$tok = (Invoke-RestMethod -Uri "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fdatabase.windows.net%2F&client_id=$ClientId" -Headers @{ Metadata = 'true' } -UseBasicParsing).access_token
$mi = New-Object System.Data.SqlClient.SqlConnection "Server=tcp:$MiHost,1433;Database=$DemoDatabase;Encrypt=true;Connect Timeout=30"
$mi.AccessToken = $tok
$mi.Open()

function Exec($cn, [string]$sql) { $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 900; return $c.ExecuteNonQuery() }
function Scalar($cn, [string]$sql) { $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 900; return $c.ExecuteScalar() }
function Table($cn, [string]$sql) { $c = $cn.CreateCommand(); $c.CommandText = $sql; $c.CommandTimeout = 900; $dt = New-Object System.Data.DataTable; $dt.Load($c.ExecuteReader()); return ,$dt }
function ErrMsg($e) { $m = $e.Exception.InnerException.Message; if (-not $m) { $m = $e.Exception.Message }; return ($m -replace '[\r\n]+', ' ' -replace '\|', '/') }
function Cell([string]$s) { return ($s -replace '\|', '/' -replace '[\r\n]+', ' ') }
function Try-Scalar($cn, [string]$sql) { try { return "OK: " + (Scalar $cn $sql) } catch { return "Fails: " + (ErrMsg $_) } }
function Ms($cn, [string]$sql) { $sw = [Diagnostics.Stopwatch]::StartNew(); [void](Table $cn $sql); $sw.Stop(); return $sw.ElapsedMilliseconds }

# Returns @{ Rows = rows returned to the client; Remote = list of "op | rows | text" for remote operators }
function Get-PlanInfo($cn, [string]$sql) {
  $c = $cn.CreateCommand(); $c.CommandTimeout = 900
  $c.CommandText = "SET STATISTICS XML ON; $sql; SET STATISTICS XML OFF;"
  $r = $c.ExecuteReader(); $plans = @(); $rows = 0; $first = $true
  do {
    $isPlan = ($r.FieldCount -eq 1 -and $r.GetName(0) -like '*Showplan*')
    while ($r.Read()) { if ($isPlan) { $plans += $r.GetString(0) } elseif ($first) { $rows++ } }
    if (-not $isPlan) { $first = $false }
  } while ($r.NextResult())
  $r.Close()
  $remote = @()
  foreach ($p in $plans) {
    $x = [xml]$p
    foreach ($op in $x.SelectNodes("//*[local-name()='RelOp']")) {
      if ($op.PhysicalOp -in 'Remote Query', 'Remote Scan') {
        $act = 0; foreach ($t in $op.SelectNodes(".//*[local-name()='RunTimeCountersPerThread']")) { $act += [int64]$t.ActualRows }
        $rq = $op.SelectSingleNode("./*[local-name()='RemoteQuery']"); $rs = $op.SelectSingleNode("./*[local-name()='RemoteScan']")
        $txt = if ($rq) { "RemoteQuery: " + $rq.RemoteQuery } elseif ($rs) { "RemoteScan of " + $rs.RemoteObject } else { '' }
        $remote += "$($op.PhysicalOp), actual rows $act, $txt"
      }
    }
  }
  return @{ Rows = $rows; Remote = $remote }
}

$R = New-Object System.Collections.Generic.List[string]
function Add([string]$s) { $R.Add($s) }
# Remember the gateway linked server's rpc out so it can be restored whatever happens
$origGwRpcOut = if ([int](Scalar $gw "SELECT CAST(is_rpc_out_enabled AS int) FROM sys.servers WHERE name = N'$GatewayLinkedServer'")) { 'true' } else { 'false' }
try {
Add "## Extended validation: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC"
Add ''
Add "SQL MI ``$MiHost`` (Entra-only, queried as the gateway VM's managed identity) -> gateway SQL Server ``$GatewayIp`` (edition: $(Scalar $gw "SELECT CAST(SERVERPROPERTY('Edition') AS nvarchar(128))"), version $(Scalar $gw "SELECT CAST(SERVERPROPERTY('ProductVersion') AS nvarchar(64))")) -> PostgreSQL via linked server $GatewayLinkedServer."
Add ''

# ============ Test 1: MI linked server provider / option variants ============
Add '### Test 1: MI linked server definitions (all with default server options, `rpc out` off)'
Add ''
Add '| Variant on MI | Definition | Four-part `COUNT(*)` from `pg.orders` | Nested `OPENQUERY` (`SELECT version()`) |'
Add '|---|---|---|---|'
$variants = [ordered]@{
  'A. "SQL Server" server type (as in SSMS)'          = @{ name = $GatewayIp; def = "EXEC sp_addlinkedserver @server = N'$GatewayIp', @srvproduct = N'SQL Server';" }
  'B. MSOLEDBSQL, no provider string (this repo)'       = @{ name = 'T_MSOLEDBSQL'; def = "EXEC sp_addlinkedserver @server = N'T_MSOLEDBSQL', @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = N'$GatewayIp';" }
  'C. SQLNCLI, no provider string'                      = @{ name = 'T_SQLNCLI'; def = "EXEC sp_addlinkedserver @server = N'T_SQLNCLI', @srvproduct = N'', @provider = N'SQLNCLI', @datasrc = N'$GatewayIp';" }
  'D. MSOLEDBSQL + Encrypt=yes;TrustServerCertificate=yes (earlier version of this repo)' = @{ name = 'T_MSOLEDBSQL_TSC'; def = "EXEC sp_addlinkedserver @server = N'T_MSOLEDBSQL_TSC', @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = N'$GatewayIp', @provstr = N'Encrypt=yes;TrustServerCertificate=yes';" }
}
foreach ($k in $variants.Keys) {
  $v = $variants[$k]; $n = $v.name
  $defRes = ''
  try {
    Exec $mi "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'$n') EXEC sp_dropserver N'$n', 'droplogins';" | Out-Null
    Exec $mi $v.def | Out-Null
    $c = $mi.CreateCommand(); $c.CommandText = "EXEC sp_addlinkedsrvlogin @rmtsrvname = @n, @useself = N'FALSE', @locallogin = NULL, @rmtuser = N'$LinkLogin', @rmtpassword = @p;"
    [void]$c.Parameters.AddWithValue('@n', $n); [void]$c.Parameters.AddWithValue('@p', $Password); [void]$c.ExecuteNonQuery()
    $defRes = 'created'
  } catch { $defRes = 'Fails: ' + (ErrMsg $_) }
  $fp = Try-Scalar $mi "SELECT COUNT(*) FROM [$n].$GatewayDatabase.pg.orders"
  $oq = Try-Scalar $mi "SELECT * FROM OPENQUERY([$n], 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''SELECT version()'')')"
  Add "| $k | $(Cell $defRes) | $(Cell $fp) | $(Cell ($oq -replace '(PostgreSQL [0-9.]+).*', '$1')) |"
  try { Exec $mi "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'$n') EXEC sp_dropserver N'$n', 'droplogins';" | Out-Null } catch {}
}
Add ''

# ============ Test 2: rpc out on MI's $LinkedServer ============
Add "### Test 2: ``rpc out`` on MI linked server ``$LinkedServer``"
Add ''
Add "| ``rpc out`` | Synonym ``COUNT(*)`` | Pushdown view | Nested ``OPENQUERY`` | ``EXEC ... AT $LinkedServer`` |"
Add '|---|---|---|---|---|'
foreach ($val in 'true', 'false') {
  Exec $mi "EXEC sp_serveroption N'$LinkedServer', N'rpc out', N'$val';" | Out-Null
  $a = Try-Scalar $mi 'SELECT COUNT(*) FROM dbo.pg_orders'
  $b = Try-Scalar $mi 'SELECT COUNT(*) FROM dbo.pg_customer_order_totals'
  $c = Try-Scalar $mi "SELECT COUNT(*) FROM OPENQUERY($LinkedServer, 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''SELECT order_id FROM public.orders WHERE order_id <= 10'')')"
  $d = Try-Scalar $mi "EXEC (N'SELECT 1') AT $LinkedServer"
  Add "| $val | $(Cell $a) | $(Cell $b) | $(Cell $c) | $(Cell $d) |"
}
Exec $mi "EXEC sp_serveroption N'$LinkedServer', N'rpc out', N'$FinalMiRpcOut';" | Out-Null
Add ''
Add "``rpc out`` on $LinkedServer left at: **$FinalMiRpcOut**"
Add ''

# ============ Test 3: rpc out on the gateway's $GatewayLinkedServer ============
Add "### Test 3: ``rpc out`` on gateway linked server ``$GatewayLinkedServer`` (reads from MI)"
Add ''
Add "| ``rpc out`` on $GatewayLinkedServer | Synonym ``COUNT(*)`` from MI | Nested ``OPENQUERY`` from MI | ``EXEC ... AT $GatewayLinkedServer`` on gateway |"
Add '|---|---|---|---|'
foreach ($val in 'false', 'true') {
  Exec $gw "EXEC sp_serveroption N'$GatewayLinkedServer', N'rpc out', N'$val';" | Out-Null
  $a = Try-Scalar $mi 'SELECT COUNT(*) FROM dbo.pg_orders'
  $b = Try-Scalar $mi "SELECT COUNT(*) FROM OPENQUERY($LinkedServer, 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''SELECT 1 AS x'')')"
  $c = Try-Scalar $gw "EXEC (N'SELECT 1') AT $GatewayLinkedServer"
  Add "| $val | $(Cell $a) | $(Cell $b) | $(Cell $c) |"
}
Add ''

# ============ Test 4: table-valued functions on the gateway ============
Exec $gw @"
CREATE OR ALTER FUNCTION pg.fn_customer_totals()
RETURNS TABLE AS RETURN
SELECT * FROM OPENQUERY($GatewayLinkedServer, 'SELECT c.customer_id, c.name, count(*)::int AS order_count, sum(o.amount)::numeric(12,2) AS total_amount FROM public.customers c JOIN public.orders o ON o.customer_id = c.customer_id GROUP BY c.customer_id, c.name');
"@ | Out-Null
Exec $gw @"
CREATE OR ALTER FUNCTION pg.fn_orders_for(@customer_id int)
RETURNS TABLE AS RETURN
SELECT * FROM pg.orders WHERE customer_id = @customer_id;
"@ | Out-Null
Exec $gw "GRANT SELECT ON pg.fn_customer_totals TO $LinkLogin; GRANT SELECT ON pg.fn_orders_for TO $LinkLogin;" | Out-Null
Add '### Test 4: table-valued functions on the gateway (the article''s alternative to views)'
Add ''
Add '| Call from MI | Result |'
Add '|---|---|'
foreach ($q in @(
    "SELECT COUNT(*) FROM $LinkedServer.$GatewayDatabase.pg.fn_customer_totals()",
    "SELECT COUNT(*) FROM OPENQUERY($LinkedServer, 'SELECT * FROM $GatewayDatabase.pg.fn_customer_totals()')",
    "SELECT COUNT(*) FROM OPENQUERY($LinkedServer, 'SELECT * FROM $GatewayDatabase.pg.fn_orders_for(3)')")) {
  Add "| ``$(Cell $q)`` | $(Cell (Try-Scalar $mi $q)) |"
}
Add ''

# ============ Test 5: where does a WHERE clause run? ============
Add '### Test 5: where a `WHERE` filter is applied'
Add ''
Add 'Rows actually moved by each remote operator, from actual execution plans (`SET STATISTICS XML ON`).'
Add ''
Add '| Query | Runs on | Rows returned | Remote operators (actual rows) |'
Add '|---|---|---|---|'
$cases = @(
  @{ cn = $mi; on = 'SQL MI'; q = 'SELECT order_id, amount FROM dbo.pg_orders WHERE order_id <= 10' },
  @{ cn = $gw; on = 'Gateway'; q = 'SELECT order_id, amount FROM pg.orders WHERE order_id <= 10' },
  @{ cn = $mi; on = 'SQL MI'; q = "SELECT order_id, amount FROM OPENQUERY($LinkedServer, 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''SELECT order_id, amount FROM public.orders WHERE order_id <= 10'')')" }
)
foreach ($cs in $cases) {
  try { $pi = Get-PlanInfo $cs.cn $cs.q; Add "| ``$(Cell $cs.q)`` | $($cs.on) | $($pi.Rows) | $(Cell ($pi.Remote -join ' ; ')) |" }
  catch { Add "| ``$(Cell $cs.q)`` | $($cs.on) | - | Fails: $(ErrMsg $_) |" }
}
Add ''

# ============ Test 6: scale - join on MI vs pushdown ============
Exec $gw "EXEC (N'DROP TABLE IF EXISTS public.orders_scale') AT $GatewayLinkedServer;" | Out-Null
Exec $gw "EXEC (N'CREATE TABLE public.orders_scale (order_id int PRIMARY KEY, customer_id int NOT NULL, amount numeric(10,2) NOT NULL)') AT $GatewayLinkedServer;" | Out-Null
Exec $gw "CREATE OR ALTER VIEW pg.orders_scale AS SELECT * FROM OPENQUERY($GatewayLinkedServer, 'SELECT order_id, customer_id, amount FROM public.orders_scale');" | Out-Null
Exec $gw "CREATE OR ALTER VIEW pg.orders_scale_totals AS SELECT * FROM OPENQUERY($GatewayLinkedServer, 'SELECT customer_id, count(*)::int AS order_count, sum(amount)::numeric(14,2) AS total_amount FROM public.orders_scale GROUP BY customer_id');" | Out-Null
Exec $gw "GRANT SELECT ON pg.orders_scale TO $LinkLogin; GRANT SELECT ON pg.orders_scale_totals TO $LinkLogin;" | Out-Null
Add '### Test 6: data volume, join on MI vs. pushdown view'
Add ''
Add 'Same aggregate (orders and total amount per customer, 5 customers), timed from the gateway VM to SQL MI, 1 warm-up + 3 runs, median shown.'
Add ''
Add '| Rows in PostgreSQL | Join/aggregate on MI (ms) | Pushdown view (ms) | Ratio | Totals identical |'
Add '|---:|---:|---:|---:|---|'
$qLocal = "SELECT customer_id, COUNT(*) AS order_count, SUM(amount) AS total_amount FROM $LinkedServer.$GatewayDatabase.pg.orders_scale GROUP BY customer_id"
$qPush  = "SELECT customer_id, order_count, total_amount FROM $LinkedServer.$GatewayDatabase.pg.orders_scale_totals"
foreach ($n in 5000, 50000, 500000) {
  try {
    Exec $gw "EXEC (N'TRUNCATE public.orders_scale') AT $GatewayLinkedServer;" | Out-Null
    Exec $gw "EXEC (N'INSERT INTO public.orders_scale SELECT g, (g % 5) + 1, round((random() * 500)::numeric, 2) FROM generate_series(1, $n) AS g') AT $GatewayLinkedServer;" | Out-Null
    Exec $gw "EXEC (N'ANALYZE public.orders_scale') AT $GatewayLinkedServer;" | Out-Null
    [void](Table $mi $qLocal); [void](Table $mi $qPush)
    $tl = @(1..3 | ForEach-Object { Ms $mi $qLocal } | Sort-Object)[1]
    $tp = @(1..3 | ForEach-Object { Ms $mi $qPush } | Sort-Object)[1]
    $a = Table $mi "$qLocal ORDER BY customer_id"; $b = Table $mi "$qPush ORDER BY customer_id"
    $same = $true
    for ($i = 0; $i -lt $a.Rows.Count; $i++) {
      if ([int64]$a.Rows[$i].order_count -ne [int64]$b.Rows[$i].order_count -or [decimal]$a.Rows[$i].total_amount -ne [decimal]$b.Rows[$i].total_amount) { $same = $false }
    }
    if ($a.Rows.Count -ne $b.Rows.Count) { $same = $false }
    $ratio = if ($tp -gt 0) { '{0:N1}x' -f ($tl / $tp) } else { '-' }
    Add ("| {0:N0} | {1} | {2} | {3} | {4} |" -f $n, $tl, $tp, $ratio, $same)
  } catch { Add ("| {0:N0} | Fails: {1} | | | |" -f $n, (ErrMsg $_)) }
}
Add ''

# ============ Test 7: hop cost - direct to PostgreSQL vs one hop vs two hops ============
Add '### Test 7: cost of each hop (baseline direct to PostgreSQL)'
Add ''
Add "The same PostgreSQL query is run three ways, all timed from the gateway VM over already-open connections: directly against PostgreSQL over ODBC (DSN ``$DsnName``, no linked server), from the gateway SQL Server through ``$GatewayLinkedServer`` (one hop), and from SQL MI through ``$LinkedServer`` and ``$GatewayLinkedServer`` (two hops, nested ``OPENQUERY``). 1 warm-up + 5 runs, median in ms."
Add ''
Add '| Query (runs in PostgreSQL) | Rows | Direct to PostgreSQL | Gateway -> PostgreSQL (1 hop) | MI -> gateway -> PostgreSQL (2 hops) | Added by the 2 hops |'
Add '|---|---:|---:|---:|---:|---:|'
$pg = New-Object System.Data.Odbc.OdbcConnection "DSN=$DsnName;UID=$PgUser;PWD=$Password"
$pg.Open()
function Median5($cn, [string]$sql) { [void](Table $cn $sql); return @(1..5 | ForEach-Object { Ms $cn $sql } | Sort-Object)[2] }
$hopQueries = [ordered]@{
  'Single-row lookup'                 = 'SELECT order_id, customer_id, amount FROM public.orders WHERE order_id = 42'
  'Aggregate per customer (pushdown)' = 'SELECT customer_id, count(*)::int AS order_count, sum(amount)::numeric(12,2) AS total_amount FROM public.orders GROUP BY customer_id'
  'All orders (5,000 rows)'           = 'SELECT order_id, customer_id, amount FROM public.orders'
}
foreach ($k in $hopQueries.Keys) {
  $q = $hopQueries[$k]
  try {
    $rows = (Table $pg $q).Rows.Count
    $t0 = Median5 $pg $q
    $t1 = Median5 $gw "SELECT * FROM OPENQUERY($GatewayLinkedServer, '$q')"
    $t2 = Median5 $mi "SELECT * FROM OPENQUERY($LinkedServer, 'SELECT * FROM OPENQUERY($GatewayLinkedServer, ''$q'')')"
    Add ("| {0} | {1:N0} | {2} | {3} | {4} | +{5} |" -f $k, $rows, $t0, $t1, $t2, ($t2 - $t0))
  } catch { Add "| $k | - | Fails: $(ErrMsg $_) | | | |" }
}
$pg.Close()
Add ''

} catch {
  Add "**Test run aborted:** $(ErrMsg $_)"; Add ''
} finally {
# ============ Cleanup (always runs) ============
$clean = @()
foreach ($t in @($GatewayIp, 'T_MSOLEDBSQL', 'T_SQLNCLI', 'T_MSOLEDBSQL_TSC')) {
  try { Exec $mi "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'$t') EXEC sp_dropserver N'$t', 'droplogins';" | Out-Null } catch { $clean += "FAILED: drop test linked server $t : $(ErrMsg $_)" }
}
foreach ($pair in @(@($mi, $LinkedServer, $FinalMiRpcOut), @($gw, $GatewayLinkedServer, $origGwRpcOut))) {
  try { Exec $pair[0] "EXEC sp_serveroption N'$($pair[1])', N'rpc out', N'$($pair[2])';" | Out-Null; $clean += "OK: rpc out on $($pair[1]) set to $($pair[2])" } catch { $clean += "FAILED: reset rpc out on $($pair[1]): $(ErrMsg $_)" }
}
foreach ($s in @(
    'DROP FUNCTION IF EXISTS pg.fn_customer_totals;',
    'DROP FUNCTION IF EXISTS pg.fn_orders_for;',
    'DROP VIEW IF EXISTS pg.orders_scale;',
    'DROP VIEW IF EXISTS pg.orders_scale_totals;',
    "EXEC (N'DROP TABLE IF EXISTS public.orders_scale') AT $GatewayLinkedServer;")) {
  try { Exec $gw $s | Out-Null; $clean += "OK: $s" } catch { $clean += "FAILED: $s : $(ErrMsg $_)" }
}
Add '### Cleanup'
Add ''
$clean | ForEach-Object { Add "- $_" }
try {
Add "- $LinkedServer rpc out now: $(Scalar $mi "SELECT CAST(is_rpc_out_enabled AS int) FROM sys.servers WHERE name = N'$LinkedServer'"); $GatewayLinkedServer rpc out now: $(Scalar $gw "SELECT CAST(is_rpc_out_enabled AS int) FROM sys.servers WHERE name = N'$GatewayLinkedServer'")"
Add "- Test linked servers left on MI: $(Scalar $mi "SELECT COUNT(*) FROM sys.servers WHERE name IN (N'$GatewayIp', N'T_MSOLEDBSQL', N'T_SQLNCLI', N'T_MSOLEDBSQL_TSC')")"
} catch { Add "- Post-cleanup check failed: $(ErrMsg $_)" }
Add ''
$gw.Close(); $mi.Close()

New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null
$R | Out-File -FilePath $OutFile -Encoding utf8
}
"DONE: $($R.Count) lines written to $OutFile"
