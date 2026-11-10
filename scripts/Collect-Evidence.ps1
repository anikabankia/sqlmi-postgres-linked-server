<#
.SYNOPSIS
  Prove the SQL MI -> gateway -> PostgreSQL path works, and print the results as Markdown.

.DESCRIPTION
  Run ON THE GATEWAY VM. The VM is inside the MI's VNet, so it can reach the MI's
  VNet-local endpoint. From your workstation, run it remotely with:

    az vm run-command invoke -g <rg> -n <gateway-vm> --command-id RunPowerShellScript `
      --scripts @scripts/Collect-Evidence.ps1 `
      --parameters "MiHost=<mi fqdn>" "ClientId=<gateway identity client id>" "PgHost=<postgres fqdn>"

  The report is also saved to -OutFile, because Run Command only returns the last
  4 KB of output. Every query runs on SQL Managed Instance. Nothing is run on the gateway or on
  PostgreSQL directly.
#>
param(
  [Parameter(Mandatory)][string]$MiHost,
  [Parameter(Mandatory)][string]$ClientId,   # gateway VM managed identity (MI's Entra admin)
  [Parameter(Mandatory)][string]$PgHost,     # PostgreSQL FQDN, for the direct-link (gap) test
  [string]$Database = 'LinkedServerDemo',
  [int]$TimingRuns = 3,
  [string]$OutFile = 'C:\sqlmi-pg-demo\evidence.md'
)

$ErrorActionPreference = 'Stop'
# MI is Entra-only: sign in as the VM's managed identity.
$tokenUri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fdatabase.windows.net%2F&client_id=$ClientId"
$cn = New-Object System.Data.SqlClient.SqlConnection "Server=tcp:$MiHost,1433;Database=$Database;Encrypt=true;TrustServerCertificate=false;Connect Timeout=30"
$cn.AccessToken = (Invoke-RestMethod -Uri $tokenUri -Headers @{ Metadata = 'true' } -UseBasicParsing).access_token
$cn.Open()

function Get-Table([string]$Sql) {
  $cmd = $cn.CreateCommand(); $cmd.CommandText = $Sql; $cmd.CommandTimeout = 600
  $dt = New-Object System.Data.DataTable
  $dt.Load($cmd.ExecuteReader())
  return ,$dt
}

function Out-Md([System.Data.DataTable]$dt) {
  $cols = $dt.Columns | ForEach-Object ColumnName
  '| ' + ($cols -join ' | ') + ' |'
  '|' + (($cols | ForEach-Object { '---' }) -join '|') + '|'
  foreach ($r in $dt.Rows) { '| ' + (($cols | ForEach-Object { "$($r[$_])".Replace('|', '\|').Replace("`n", ' ') }) -join ' | ') + ' |' }
  ''
}

function Show([string]$Title, [string]$Sql) {
  "### $Title"; ''
  '```sql'; $Sql.Trim(); '```'; ''
  Out-Md (Get-Table $Sql)
}

$report = & {
  "## Evidence run: $((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm')) UTC"
  ''
  "All queries were executed on **Azure SQL Managed Instance** ``$MiHost``, database ``$Database``, authenticated with Microsoft Entra (the instance is Entra-only)."
  ''

  Show '1. This is Azure SQL Managed Instance' @"
  SELECT @@SERVERNAME AS server_name,
         SERVERPROPERTY('EngineEdition') AS engine_edition,  -- 8 = Azure SQL Managed Instance
         SERVERPROPERTY('Edition')       AS edition,
         SERVERPROPERTY('ProductVersion') AS product_version
"@

  Show '2. Linked servers defined on MI' @"
  SELECT name, product, provider, data_source, is_rpc_out_enabled
  FROM sys.servers WHERE is_linked = 1
"@

  # --- The gap: a direct PostgreSQL linked server on MI ------------------------
  # MI accepts the DEFINITION (sp_addlinkedserver / sp_addlinkedsrvlogin succeed),
  # but no query can run: MI has no PostgreSQL ODBC driver and no PostgreSQL OLE DB
  # provider, and you cannot install either. A SQL login mapping is supplied so the
  # failure is not an authentication artefact of the Entra-only instance.
  '### 3. The product gap: MI cannot query PostgreSQL directly'; ''
  'MI accepts a linked server *definition* for a non-SQL Server provider, but any query against it fails. A SQL-auth login mapping is supplied so authentication is not the blocker.'; ''
  $attempts = [ordered]@{
    'MSDASQL (ODBC) with DSN'                    = "@provider = N'MSDASQL', @datasrc = N'PGLAB'"
    'MSDASQL (ODBC) with driver connection string' = "@provider = N'MSDASQL', @provstr = N'Driver={PostgreSQL Unicode(x64)};Server=$PgHost;Port=5432;Database=labdb;SSLmode=require'"
    'PostgreSQL OLE DB provider (PGNP)'          = "@provider = N'PGNP', @datasrc = N'$PgHost'"
  }
  '| Attempt | sp_addlinkedserver + sp_addlinkedsrvlogin | SELECT via OPENQUERY |'
  '|---|---|---|'
  foreach ($k in $attempts.Keys) {
    $n = 'PG_DIRECT'
    $steps = @(
      "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'$n') EXEC sp_dropserver N'$n', 'droplogins'; EXEC sp_addlinkedserver @server = N'$n', @srvproduct = N'PostgreSQL', $($attempts[$k]); EXEC sp_addlinkedsrvlogin @rmtsrvname = N'$n', @useself = N'FALSE', @locallogin = NULL, @rmtuser = N'pgadmin', @rmtpassword = N'not-reached';",
      "SELECT * FROM OPENQUERY($n, 'SELECT 1 AS x');")
    $res = foreach ($st in $steps) {
      try { $c = $cn.CreateCommand(); $c.CommandText = $st; $c.CommandTimeout = 60; [void]$c.ExecuteNonQuery(); 'Succeeded' }
      catch { $m = $_.Exception.InnerException.Message; if (-not $m) { $m = $_.Exception.Message }; 'Fails: ' + ($m -replace '[
]+', ' ' -replace '\|', '/') }
    }
    "| $k | $($res[0]) | $($res[1]) |"
    try { $c = $cn.CreateCommand(); $c.CommandText = "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = N'$n') EXEC sp_dropserver N'$n', 'droplogins';"; [void]$c.ExecuteNonQuery() } catch {}
  }
  ''

  Show '4. The backend really is PostgreSQL (nested OPENQUERY through both hops)' @"
  SELECT *
  FROM OPENQUERY(PGGATEWAY,
    'SELECT * FROM OPENQUERY(PG_LAB, ''SELECT version() AS postgres_version, current_database() AS db, inet_server_addr()::text AS pg_server_ip'')')
"@

  Show '5. Four-part name through the gateway' @"
  SELECT TOP (5) * FROM PGGATEWAY.PgGateway.pg.customers ORDER BY customer_id
"@

  Show '6. Synonyms: app-friendly local names, joined on MI' @"
  SELECT c.city, COUNT(*) AS orders, SUM(o.amount) AS total_amount
  FROM dbo.pg_customers AS c
  JOIN dbo.pg_orders    AS o ON o.customer_id = c.customer_id
  GROUP BY c.city
  ORDER BY c.city
"@

  Show '7. Pushdown view: join + aggregate executed inside PostgreSQL' @"
  SELECT * FROM dbo.pg_customer_order_totals ORDER BY customer_id
"@

  # --- Timing --------------------------------------------------------------------
  $queries = [ordered]@{
    'Join on MI (pulls all 5,000 orders over both hops)' = 'SELECT c.customer_id, COUNT(*) AS n, SUM(o.amount) AS t FROM dbo.pg_customers c JOIN dbo.pg_orders o ON o.customer_id = c.customer_id GROUP BY c.customer_id'
    'Pushdown view (5 rows cross the wire)'             = 'SELECT * FROM dbo.pg_customer_order_totals'
    'Single-row lookup via nested OPENQUERY'             = "SELECT * FROM OPENQUERY(PGGATEWAY, 'SELECT * FROM OPENQUERY(PG_LAB, ''SELECT * FROM public.orders WHERE order_id = 42'')')"
  }
  '### 8. Latency (milliseconds, measured from the client, warm)'; ''
  "| Query | " + ((1..$TimingRuns | ForEach-Object { "Run $_" }) -join ' | ') + ' |'
  '|---|' + ((1..$TimingRuns | ForEach-Object { '---:' }) -join '|') + '|'
  foreach ($k in $queries.Keys) {
    [void](Get-Table $queries[$k])   # warm-up
    $t = foreach ($i in 1..$TimingRuns) {
      $sw = [Diagnostics.Stopwatch]::StartNew(); [void](Get-Table $queries[$k]); $sw.Stop(); $sw.ElapsedMilliseconds
    }
    "| $k | " + ($t -join ' | ') + ' |'
  }
  ''
}
$cn.Close()
New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null
$report | Out-File -FilePath $OutFile -Encoding utf8
$report
