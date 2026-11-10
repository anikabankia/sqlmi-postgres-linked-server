output "resource_group" {
  description = "Resource group containing the lab."
  value       = azurerm_resource_group.lab.name
}

output "managed_instance_fqdn" {
  description = "SQL Managed Instance VNet-local endpoint (reachable from inside the VNet only)."
  value       = azurerm_mssql_managed_instance.lab.fqdn
}

output "gateway_vm" {
  description = "SQL Server gateway VM name (RDP via Bastion)."
  value       = module.gateway.name
}

output "gateway_identity_client_id" {
  description = "Client ID of the gateway VM's managed identity (MI's Entra admin)."
  value       = azurerm_user_assigned_identity.gateway.client_id
}

output "gateway_private_ip" {
  description = "Gateway VM private IP; the MI linked server's data source."
  value       = local.gateway_ip
}

output "postgres_fqdn" {
  description = "PostgreSQL Flexible Server FQDN (private DNS)."
  value       = azurerm_postgresql_flexible_server.lab.fqdn
}

output "logins" {
  description = "Usernames for each component. All share admin_password."
  value = {
    gateway_vm_rdp     = var.admin_username
    gateway_sql_admin  = local.sql_admin
    mi_entra_admin     = azurerm_user_assigned_identity.gateway.name
    postgres_admin     = local.pg_admin
    mi_to_gateway_link = local.link_login
  }
}

output "admin_password" {
  description = "Generated password shared by every credential in the lab."
  value       = random_password.admin.result
  sensitive   = true
}

output "next_steps" {
  description = "How to collect the evidence and reach the lab."
  value       = <<-EOT
    Collect the evidence from the repo root (runs on the gateway VM, queries execute on SQL MI):
      az vm run-command invoke -g ${azurerm_resource_group.lab.name} -n ${module.gateway.name} \
        --command-id RunPowerShellScript --scripts @scripts/Collect-Evidence.ps1 \
        --parameters "MiHost=${azurerm_mssql_managed_instance.lab.fqdn}" \
                     "ClientId=${azurerm_user_assigned_identity.gateway.client_id}" \
                     "PgHost=${azurerm_postgresql_flexible_server.lab.fqdn}"
      (full report on the VM: C:\sqlmi-pg-demo\evidence.md)

    Interactive access: Azure portal -> ${module.gateway.name} -> Connect -> Bastion
      User ${var.admin_username}, password: terraform output -raw admin_password

    In-guest setup logs on the VM: C:\sqlmi-pg-demo\gateway_setup.log, C:\sqlmi-pg-demo\mi_link.log
  EOT
}
