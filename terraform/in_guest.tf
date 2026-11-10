###############################################################################
# In-guest wiring (gated by var.configure_in_guest).
#
# Two Run Commands on the gateway VM, in order:
#
#   1. gateway-setup  (scripts/gateway_setup.ps1)
#      psqlODBC x64 -> System DSN -> linked server PG_LAB (MSDASQL) -> sample
#      tables/rows in PostgreSQL (EXEC ... AT) -> PgGateway database with pg.*
#      views over OPENQUERY -> least-privilege login mi_link for the MI hop.
#
#   2. mi-link        (scripts/mi_link.ps1)
#      Runs from the gateway VM against the MI's VNet-local endpoint (MI has no
#      other management path inside the lab): linked server PGGATEWAY on MI ->
#      LinkedServerDemo database with synonyms -> smoke-test query through both
#      hops.
#
# Run Command (not CustomScriptExtension) because it takes a real script with
# protected parameters, so the password never appears in a command line.
# Logs: C:\sqlmi-pg-demo\*.log on the gateway VM.
###############################################################################

locals {
  in_guest = var.configure_in_guest
}

resource "azurerm_virtual_machine_run_command" "gateway_setup" {
  count              = local.in_guest ? 1 : 0
  name               = "gateway-setup"
  location           = azurerm_resource_group.lab.location
  virtual_machine_id = module.gateway.resource_id
  tags               = local.tags

  source {
    script = file("${path.module}/../scripts/gateway_setup.ps1")
  }

  parameter {
    name  = "PgHost"
    value = azurerm_postgresql_flexible_server.lab.fqdn
  }
  parameter {
    name  = "PgDatabase"
    value = local.pg_database
  }
  parameter {
    name  = "PgUser"
    value = local.pg_admin
  }
  parameter {
    name  = "DsnName"
    value = local.odbc_dsn
  }
  parameter {
    name  = "LinkedServer"
    value = local.gw_link_name
  }
  parameter {
    name  = "GatewayDatabase"
    value = local.gw_database
  }
  parameter {
    name  = "SqlAdmin"
    value = local.sql_admin
  }
  parameter {
    name  = "LinkLogin"
    value = local.link_login
  }
  protected_parameter {
    name  = "PasswordB64"
    value = base64encode(random_password.admin.result)
  }

  depends_on = [
    azurerm_mssql_virtual_machine.gateway,
    azurerm_postgresql_flexible_server_database.lab,
  ]
}

resource "azurerm_virtual_machine_run_command" "mi_link" {
  count              = local.in_guest ? 1 : 0
  name               = "mi-link"
  location           = azurerm_resource_group.lab.location
  virtual_machine_id = module.gateway.resource_id
  tags               = local.tags

  source {
    script = file("${path.module}/../scripts/mi_link.ps1")
  }

  parameter {
    name  = "MiHost"
    value = azurerm_mssql_managed_instance.lab.fqdn
  }
  parameter {
    name  = "ClientId"
    value = azurerm_user_assigned_identity.gateway.client_id
  }
  parameter {
    name  = "GatewayAddress"
    value = local.gateway_ip
  }
  parameter {
    name  = "LinkedServer"
    value = local.mi_link_name
  }
  parameter {
    name  = "GatewayDatabase"
    value = local.gw_database
  }
  parameter {
    name  = "LinkLogin"
    value = local.link_login
  }
  parameter {
    name  = "DemoDatabase"
    value = local.mi_database
  }
  protected_parameter {
    name  = "PasswordB64"
    value = base64encode(random_password.admin.result)
  }

  depends_on = [azurerm_virtual_machine_run_command.gateway_setup]
}
