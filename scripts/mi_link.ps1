<#
.SYNOPSIS
  Hop 1 of the SQL MI heterogeneous linked server workaround: point SQL Managed
  Instance at the SQL Server gateway VM.

.DESCRIPTION
  Runs as SYSTEM via an Azure Run Command on the gateway VM, which is inside the
  MI's VNet and so can reach the MI's VNet-local endpoint. Idempotent.

    1. On MI: linked server <LinkedServer> -> gateway VM (MSOLEDBSQL), login
       mapping to <LinkLogin>, rpc out on (for nested OPENQUERY / EXEC AT).
    2. On MI: database <DemoDatabase> with synonyms over the gateway's pg.* views,
       so applications see local-looking names.
    3. Smoke test through both hops.

  Log: C:\sqlmi-pg-demo\mi_link.log
#>
param(
  [Parameter(Mandatory)][string]$MiHost,
  [Parameter(Mandatory)][string]$ClientId,   # managed identity that is MI's Entra admin
  [Parameter(Mandatory)][string]$GatewayAddress,
  [Parameter(Mandatory)][string]$LinkedServer,
  [Parameter(Mandatory)][string]$GatewayDatabase,
  [Parameter(Mandatory)][string]$LinkLogin,
  [Parameter(Mandatory)][string]$DemoDatabase,
  [Parameter(Mandatory)][string]$PasswordB64
)

$ErrorActionPreference = 'Stop'
$workDir = 'C:\sqlmi-pg-demo'
$logFile = Join-Path $workDir 'mi_link.log'
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

function Log([string]$Message) {
  "{0:u}  {1}" -f (Get-Date), $Message | Tee-Object -FilePath $logFile -Append
}

$Password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PasswordB64))

try {
  Log "=== mi_link start (MI=$MiHost, gateway=$GatewayAddress) ==="

  # MI is Entra-only. Authenticate as the VM's user-assigned managed identity
  # (MI's Entra admin) with a token from the instance metadata service. MI
  # presents a publicly trusted certificate, so full validation is on.
  $cs = "Server=tcp:$MiHost,1433;Database=master;Encrypt=true;TrustServerCertificate=false;Connect Timeout=30"
  $tokenUri = "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https%3A%2F%2Fdatabase.windows.net%2F&client_id=$ClientId"
  $cn = $null
  $deadline = (Get-Date).AddMinutes(20)
  while ($true) {
    try {
      $token = (Invoke-RestMethod -Uri $tokenUri -Headers @{ Metadata = 'true' } -UseBasicParsing).access_token
      $cn = New-Object System.Data.SqlClient.SqlConnection $cs
      $cn.AccessToken = $token
      $cn.Open(); break
    } catch {
      if ((Get-Date) -gt $deadline) { throw "Could not connect to MI $MiHost within 20 minutes: $($_.Exception.Message)" }
      Start-Sleep -Seconds 20
    }
  }
  Log 'Connected to SQL Managed Instance (Entra token, managed identity).'

  function Invoke-Sql([string]$Sql, [hashtable]$Params = @{}, [switch]$Scalar) {
    $cmd = $cn.CreateCommand()
    $cmd.CommandText    = $Sql
    $cmd.CommandTimeout = 600
    foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) }
    if ($Scalar) { return $cmd.ExecuteScalar() }
    [void]$cmd.ExecuteNonQuery()
  }

  # --- 1. Linked server MI -> gateway ---------------------------------------
  # The gateway's SQL Server uses a self-signed certificate, so the hop encrypts
  # but trusts it. In production, install a CA-issued cert on the gateway and
  # drop TrustServerCertificate.
  Invoke-Sql "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @n) EXEC sp_dropserver @server = @n, @droplogins = 'droplogins';" @{ '@n' = $LinkedServer }
  Invoke-Sql "EXEC sp_addlinkedserver @server = @n, @srvproduct = N'', @provider = N'MSOLEDBSQL', @datasrc = @ds, @provstr = N'Encrypt=yes;TrustServerCertificate=yes';" @{ '@n' = $LinkedServer; '@ds' = $GatewayAddress }
  Invoke-Sql "EXEC sp_addlinkedsrvlogin @rmtsrvname = @n, @useself = N'FALSE', @locallogin = NULL, @rmtuser = @u, @rmtpassword = @p;" @{ '@n' = $LinkedServer; '@u' = $LinkLogin; '@p' = $Password }
  Invoke-Sql "EXEC sp_serveroption @server = @n, @optname = N'rpc out', @optvalue = N'true';" @{ '@n' = $LinkedServer }
  Log "Linked server $LinkedServer -> $GatewayAddress created (login $LinkLogin, rpc out on)."

  # --- 2. Demo database + synonyms ------------------------------------------
  Invoke-Sql "IF DB_ID(@d) IS NULL BEGIN DECLARE @s nvarchar(300) = N'CREATE DATABASE ' + QUOTENAME(@d); EXEC (@s); END" @{ '@d' = $DemoDatabase }
  $cn.ChangeDatabase($DemoDatabase)
  foreach ($obj in 'customers', 'orders', 'customer_order_totals') {
    Invoke-Sql @"
IF OBJECT_ID(N'dbo.pg_$obj', N'SN') IS NOT NULL DROP SYNONYM dbo.pg_$obj;
CREATE SYNONYM dbo.pg_$obj FOR [$LinkedServer].[$GatewayDatabase].[pg].[$obj];
"@
  }
  Log "Database $DemoDatabase with synonyms dbo.pg_customers, dbo.pg_orders, dbo.pg_customer_order_totals."

  # --- 3. Smoke test: MI -> gateway -> PostgreSQL ----------------------------
  $n = Invoke-Sql 'SELECT COUNT(*) FROM dbo.pg_orders;' -Scalar
  Log "Smoke test on MI: SELECT COUNT(*) FROM dbo.pg_orders = $n"
  $cn.Close()
  Log '=== mi_link OK ==='
}
catch {
  Log "ERROR: $($_.Exception.Message)"
  Log $_.ScriptStackTrace
  exit 1
}
