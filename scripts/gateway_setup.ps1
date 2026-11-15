<#
.SYNOPSIS
  Hop 2 of the SQL MI heterogeneous linked server workaround: make the SQL Server
  gateway VM able to query Azure Database for PostgreSQL, and expose it as views.

.DESCRIPTION
  Runs as SYSTEM via an Azure Run Command. Idempotent: safe to re-run.

    1. Install the 64-bit psqlODBC driver.
    2. Create a 64-bit System DSN pointing at the PostgreSQL server (SSL required).
    3. Create linked server <LinkedServer> using MSDASQL (OLE DB Provider for ODBC)
       over that DSN, with a login mapping to the PostgreSQL admin; enable RPC out.
    4. Seed public.customers / public.orders in PostgreSQL through EXEC ... AT.
    5. Create <GatewayDatabase> with schema pg and OPENQUERY views - the objects MI
       will reach with four-part names. One view pre-aggregates in PostgreSQL to
       demonstrate pushdown.
    6. Create SQL login <LinkLogin> (db_datareader on <GatewayDatabase> only) for
       MI's linked server login mapping.

  Log: C:\sqlmi-pg-demo\gateway_setup.log
#>
param(
  [Parameter(Mandatory)][string]$PgHost,
  [Parameter(Mandatory)][string]$PgDatabase,
  [Parameter(Mandatory)][string]$PgUser,
  [Parameter(Mandatory)][string]$DsnName,
  [Parameter(Mandatory)][string]$LinkedServer,
  [Parameter(Mandatory)][string]$GatewayDatabase,
  [Parameter(Mandatory)][string]$SqlAdmin,
  [Parameter(Mandatory)][string]$LinkLogin,
  [Parameter(Mandatory)][string]$PasswordB64
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is ~10x slower with the progress bar
$workDir = 'C:\sqlmi-pg-demo'
$logFile = Join-Path $workDir 'gateway_setup.log'
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

function Log([string]$Message) {
  $line = "{0:u}  {1}" -f (Get-Date), $Message
  $line | Tee-Object -FilePath $logFile -Append
}

$Password = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($PasswordB64))
# Doubled single quotes for the few places a literal is unavoidable (CREATE LOGIN).
$PasswordSql = $Password.Replace("'", "''")

# psqlODBC release pinned for reproducibility. Bump deliberately.
$PsqlOdbcUrl = 'https://ftp.postgresql.org/pub/odbc/releases/REL-18_00_0006/psqlodbc_x64.msi'
# SHA-256 of that MSI; the install is refused if the download does not match.
$PsqlOdbcSha256 = '8962543113DF83410B74F113DB1EF80717B65A1DC7869E18C24BD852DD65535F'

try {
  Log "=== gateway_setup start (PgHost=$PgHost, Dsn=$DsnName, LinkedServer=$LinkedServer) ==="

  # --- 1. psqlODBC driver ----------------------------------------------------
  $driver = Get-OdbcDriver -Platform '64-bit' | Where-Object Name -like 'PostgreSQL Unicode*' | Select-Object -First 1
  if (-not $driver) {
    Log "Downloading psqlODBC from $PsqlOdbcUrl"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $msi = Join-Path $workDir 'psqlodbc_x64.msi'
    Invoke-WebRequest -Uri $PsqlOdbcUrl -OutFile $msi -UseBasicParsing
    $hash = (Get-FileHash -Path $msi -Algorithm SHA256).Hash
    if ($hash -ne $PsqlOdbcSha256) { throw "psqlODBC MSI hash mismatch: expected $PsqlOdbcSha256, got $hash" }
    Log "psqlODBC MSI SHA-256 verified."
    $p = Start-Process msiexec.exe -Wait -PassThru -ArgumentList @(
      '/i', "`"$msi`"", '/qn', '/norestart', '/l*v', "`"$workDir\psqlodbc_install.log`"")
    if ($p.ExitCode -notin 0, 3010) { throw "psqlODBC install failed, msiexec exit code $($p.ExitCode)" }
    $driver = Get-OdbcDriver -Platform '64-bit' | Where-Object Name -like 'PostgreSQL Unicode*' | Select-Object -First 1
    if (-not $driver) { throw 'psqlODBC installed but no "PostgreSQL Unicode" 64-bit driver is registered.' }
  }
  Log "ODBC driver: $($driver.Name)"

  # --- 2. System DSN (64-bit) ------------------------------------------------
  # Password is NOT stored in the DSN; the linked server login mapping supplies it.
  Get-OdbcDsn -Name $DsnName -DsnType System -Platform '64-bit' -ErrorAction SilentlyContinue |
    Remove-OdbcDsn -ErrorAction SilentlyContinue
  Add-OdbcDsn -Name $DsnName -DriverName $driver.Name -DsnType System -Platform '64-bit' -SetPropertyValue @(
    "Servername=$PgHost", 'Port=5432', "Database=$PgDatabase", "Username=$PgUser", 'SSLmode=require')
  Log "System DSN '$DsnName' -> ${PgHost}:5432/$PgDatabase (sslmode=require)"

  # Name resolution goes through the VNet-linked private DNS zone; fail early and
  # clearly if it doesn't, rather than with an opaque OLE DB error later.
  $tcp = Test-NetConnection -ComputerName $PgHost -Port 5432 -WarningAction SilentlyContinue
  if (-not $tcp.TcpTestSucceeded) { throw "Cannot reach ${PgHost}:5432 from the gateway (DNS or network)." }
  Log "TCP 5432 to PostgreSQL OK ($($tcp.RemoteAddress))"

  # --- SQL connection (SQL auth: the IaaS extension created $SqlAdmin) -------
  $cs = "Server=localhost;Database=master;User ID=$SqlAdmin;Password=$Password;Encrypt=true;TrustServerCertificate=true;Connect Timeout=15"
  $cn = $null
  $deadline = (Get-Date).AddMinutes(15)
  while ($true) {
    try { $cn = New-Object System.Data.SqlClient.SqlConnection $cs; $cn.Open(); break }
    catch {
      if ((Get-Date) -gt $deadline) { throw "SQL Server did not accept $SqlAdmin within 15 minutes: $($_.Exception.Message)" }
      Start-Sleep -Seconds 15
    }
  }
  Log 'Connected to local SQL Server.'

  function Invoke-Sql([string]$Sql, [hashtable]$Params = @{}, [switch]$Scalar) {
    $cmd = $cn.CreateCommand()
    $cmd.CommandText    = $Sql
    $cmd.CommandTimeout = 300
    foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) }
    if ($Scalar) { return $cmd.ExecuteScalar() }
    [void]$cmd.ExecuteNonQuery()
  }

  # --- 3. Linked server to PostgreSQL via MSDASQL ----------------------------
  # MSDASQL must load in-process for a linked server to use it.
  Invoke-Sql "EXEC master.dbo.sp_MSset_oledb_prop N'MSDASQL', N'AllowInProcess', 1;"
  Invoke-Sql "IF EXISTS (SELECT 1 FROM sys.servers WHERE name = @n) EXEC sp_dropserver @server = @n, @droplogins = 'droplogins';" @{ '@n' = $LinkedServer }
  Invoke-Sql "EXEC sp_addlinkedserver @server = @n, @srvproduct = N'PostgreSQL', @provider = N'MSDASQL', @datasrc = @dsn;" @{ '@n' = $LinkedServer; '@dsn' = $DsnName }
  Invoke-Sql "EXEC sp_addlinkedsrvlogin @rmtsrvname = @n, @useself = N'FALSE', @locallogin = NULL, @rmtuser = @u, @rmtpassword = @p;" @{ '@n' = $LinkedServer; '@u' = $PgUser; '@p' = $Password }
  # rpc out is the one non-default option, and only because step 4 seeds the
  # sample data with EXEC ... AT. Reads (views, OPENQUERY) do not need it.
  Invoke-Sql "EXEC sp_serveroption @server = @n, @optname = N'rpc out', @optvalue = N'true';" @{ '@n' = $LinkedServer }
  Log "Linked server $LinkedServer (MSDASQL -> DSN $DsnName) created; rpc out on (for EXEC ... AT seeding)."

  # --- 4. Sample data in PostgreSQL (pass-through DDL/DML with EXEC ... AT) --
  $ls = "[$LinkedServer]"
  $pgStatements = @(
    'CREATE TABLE IF NOT EXISTS public.customers (customer_id int PRIMARY KEY, name varchar(100) NOT NULL, city varchar(50) NOT NULL, created_at timestamp NOT NULL DEFAULT now())',
    "INSERT INTO public.customers (customer_id, name, city) VALUES (1,'Contoso','Seattle'),(2,'Fabrikam','Atlanta'),(3,'Northwind','Boston'),(4,'Tailspin','Dallas'),(5,'Woodgrove','Chicago') ON CONFLICT (customer_id) DO NOTHING",
    'CREATE TABLE IF NOT EXISTS public.orders (order_id int PRIMARY KEY, customer_id int NOT NULL REFERENCES public.customers(customer_id), amount numeric(10,2) NOT NULL, order_date date NOT NULL)',
    'INSERT INTO public.orders (order_id, customer_id, amount, order_date) SELECT g, (g % 5) + 1, round((random() * 500)::numeric, 2), current_date - (g % 90) FROM generate_series(1, 5000) AS g ON CONFLICT (order_id) DO NOTHING'
  )
  foreach ($s in $pgStatements) {
    Invoke-Sql ("EXEC (N'{0}') AT {1};" -f $s.Replace("'", "''"), $ls)
  }
  $pgRows = Invoke-Sql "SELECT cnt FROM OPENQUERY($ls, 'SELECT count(*)::int AS cnt FROM public.orders');" -Scalar
  Log "PostgreSQL seeded: public.orders has $pgRows rows."

  # --- 5. Gateway database + pg.* views -------------------------------------
  Invoke-Sql "IF DB_ID(@d) IS NULL BEGIN DECLARE @s nvarchar(300) = N'CREATE DATABASE ' + QUOTENAME(@d); EXEC (@s); END" @{ '@d' = $GatewayDatabase }
  $cn.ChangeDatabase($GatewayDatabase)
  Invoke-Sql "IF SCHEMA_ID(N'pg') IS NULL EXEC (N'CREATE SCHEMA pg');"
  # Explicit casts in the PostgreSQL query keep MSDASQL's type mapping predictable
  # (unbounded numeric and bigint otherwise surface oddly on the SQL side).
  Invoke-Sql @"
CREATE OR ALTER VIEW pg.customers AS
SELECT * FROM OPENQUERY($ls, 'SELECT customer_id, name, city, created_at FROM public.customers');
"@
  Invoke-Sql @"
CREATE OR ALTER VIEW pg.orders AS
SELECT * FROM OPENQUERY($ls, 'SELECT order_id, customer_id, amount, order_date FROM public.orders');
"@
  Invoke-Sql @"
-- Pushdown: the join + aggregate run inside PostgreSQL; only 5 rows cross the wire.
CREATE OR ALTER VIEW pg.customer_order_totals AS
SELECT * FROM OPENQUERY($ls, 'SELECT c.customer_id, c.name, c.city, count(*)::int AS order_count, sum(o.amount)::numeric(12,2) AS total_amount FROM public.customers c JOIN public.orders o ON o.customer_id = c.customer_id GROUP BY c.customer_id, c.name, c.city');
"@
  Log "Database $GatewayDatabase with views pg.customers, pg.orders, pg.customer_order_totals."

  # --- 6. Login MI uses for the hop ------------------------------------------
  $cn.ChangeDatabase('master')
  Invoke-Sql @"
IF SUSER_ID(N'$LinkLogin') IS NULL
  CREATE LOGIN [$LinkLogin] WITH PASSWORD = N'$PasswordSql', CHECK_POLICY = OFF, DEFAULT_DATABASE = [$GatewayDatabase];
ELSE
  ALTER LOGIN [$LinkLogin] WITH PASSWORD = N'$PasswordSql';
"@
  $cn.ChangeDatabase($GatewayDatabase)
  Invoke-Sql @"
IF USER_ID(N'$LinkLogin') IS NULL CREATE USER [$LinkLogin] FOR LOGIN [$LinkLogin];
ALTER ROLE db_datareader ADD MEMBER [$LinkLogin];
"@
  Log "Login $LinkLogin created (db_datareader on $GatewayDatabase only)."

  # --- Smoke test, as the same path MI will use ------------------------------
  $n = Invoke-Sql 'SELECT COUNT(*) FROM pg.orders;' -Scalar
  Log "Smoke test: SELECT COUNT(*) FROM $GatewayDatabase.pg.orders = $n"
  $cn.Close()
  Log '=== gateway_setup OK ==='
}
catch {
  Log "ERROR: $($_.Exception.Message)"
  Log $_.ScriptStackTrace
  exit 1
}
